//! Interactive terminal dashboard (`ratatui`) for `termaxald`.
//!
//! Hot-switchable: detaching (`q`) leaves the daemon and all tunnels running;
//! re-attaching (`termaxal` or `termaxal tui`) immediately shows live state.
//! Supports dual-view: Switchboard (port forwards & proxies) and SFTP File Browser.

use std::collections::HashMap;
use std::io;
use std::time::{Duration, Instant};

use anyhow::Result;
use base64ct::{Base64, Encoding};
use ratatui::backend::CrosstermBackend;
use ratatui::crossterm::cursor::{Hide, Show};
use ratatui::crossterm::event::{self, Event, KeyCode, KeyEventKind, KeyModifiers};
use ratatui::crossterm::execute;
use ratatui::crossterm::terminal::{
    EnterAlternateScreen, LeaveAlternateScreen, disable_raw_mode, enable_raw_mode,
};
use ratatui::layout::{Alignment, Constraint, Direction, Layout, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Clear, Paragraph, Row, Table, TableState, Wrap};
use ratatui::{Frame, Terminal};
use serde_json::json;
use termaxal_core::protocol::{
    DaemonStatus, SftpEntry, SftpListParams, SftpListResult, SftpMkdirParams, SftpReadParams,
    SftpReadResult, SftpRemoveParams, TunnelInfo, TunnelKind, TunnelList, TunnelUpParams,
    TunnelUpResult, method,
};

use crate::{
    Conn, Ctx, confirm_host_key, format_time, human_bytes, parse_port, parse_remote, tunnel_up_with,
};

#[derive(Clone, Copy, PartialEq, Eq)]
enum ActiveView {
    Switchboard,
    Files,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum PromptKind {
    Local,
    Dynamic,
    Remote,
    SftpHost,
    SftpMkdir,
}

impl PromptKind {
    fn title(self) -> &'static str {
        match self {
            PromptKind::Local => {
                " New Local Forward (-L): <host> <[remote_host:]remote_port> [local_port] "
            }
            PromptKind::Dynamic => " New SOCKS5 Proxy (-D): <host> [local_port (default 1080)] ",
            PromptKind::Remote => " New Remote Forward (-R): <host> <remote_port> <local_port> ",
            PromptKind::SftpHost => " Connect SFTP File Browser: <host> ",
            PromptKind::SftpMkdir => " Create Remote Directory: <directory_name> ",
        }
    }

    fn placeholder(self) -> &'static str {
        match self {
            PromptKind::Local => "e.g. gpu-box 8188   or   prod db.internal:5432 15432",
            PromptKind::Dynamic => "e.g. bastion 1080",
            PromptKind::Remote => "e.g. devbox 9000 3000",
            PromptKind::SftpHost => "e.g. devbox or user@server:22",
            PromptKind::SftpMkdir => "e.g. build_artifacts",
        }
    }
}

struct RateSample {
    up: u64,
    down: u64,
    up_per_sec: f64,
    down_per_sec: f64,
    at: Instant,
}

struct SftpState {
    host: String,
    current_path: String,
    canonical_path: String,
    entries: Vec<SftpEntry>,
    table_state: TableState,
    preview: Option<(String, String)>,
}

impl SftpState {
    fn new(host: String) -> Self {
        Self {
            host,
            current_path: ".".into(),
            canonical_path: String::new(),
            entries: Vec::new(),
            table_state: TableState::default(),
            preview: None,
        }
    }

    fn selected_entry(&self) -> Option<&SftpEntry> {
        self.table_state
            .selected()
            .and_then(|i| self.entries.get(i))
    }

    fn move_selection(&mut self, delta: isize) {
        if self.entries.is_empty() {
            self.table_state.select(None);
            return;
        }
        let cur = self.table_state.selected().unwrap_or(0) as isize;
        let next = (cur + delta).rem_euclid(self.entries.len() as isize) as usize;
        self.table_state.select(Some(next));
    }

    fn update_entries(&mut self, result: SftpListResult) {
        self.host = result.host;
        self.canonical_path = result.canonical_path;
        self.entries = result.entries;
        if self.entries.is_empty() {
            self.table_state.select(None);
        } else {
            let idx = self
                .table_state
                .selected()
                .unwrap_or(0)
                .min(self.entries.len() - 1);
            self.table_state.select(Some(idx));
        }
    }
}

/// Destructive action awaiting a y/N answer.
enum Confirm {
    DeleteEntry(SftpEntry),
    CloseTunnel { id: u64, active: u64 },
}

impl Confirm {
    fn message(&self) -> String {
        match self {
            Confirm::DeleteEntry(e) => format!("Delete {} ({})? [y/N]", e.name, e.path),
            Confirm::CloseTunnel { id, active } => {
                format!("Tunnel {id} has {active} active connection(s). Close it? [y/N]")
            }
        }
    }
}

/// Only an explicit `y`/`Y` accepts; every other key cancels.
fn confirm_accepts(code: KeyCode) -> bool {
    matches!(code, KeyCode::Char('y') | KeyCode::Char('Y'))
}

/// Closing a tunnel needs confirmation only while it has live connections.
fn tunnel_close_confirm(t: &TunnelInfo) -> Option<Confirm> {
    (t.active_connections > 0).then_some(Confirm::CloseTunnel {
        id: t.id,
        active: t.active_connections,
    })
}

struct App {
    confirm: Option<Confirm>,
    view: ActiveView,
    status: Option<DaemonStatus>,
    tunnels: Vec<TunnelInfo>,
    rates: HashMap<u64, RateSample>,
    table_state: TableState,
    sftp: Option<SftpState>,
    prompt: Option<(PromptKind, String)>,
    banner: Option<(String, bool)>,
    /// Message currently being timed and when it was first seen.
    banner_seen: Option<(String, Instant)>,
    help: bool,
}

/// How long a banner stays visible before auto-dismissing.
const BANNER_TIMEOUT: Duration = Duration::from_secs(5);

impl App {
    fn new() -> Self {
        Self {
            confirm: None,
            view: ActiveView::Switchboard,
            status: None,
            tunnels: Vec::new(),
            rates: HashMap::new(),
            table_state: TableState::default(),
            sftp: None,
            prompt: None,
            banner: None,
            banner_seen: None,
            help: false,
        }
    }

    /// Start timing a new banner, and clear it once `BANNER_TIMEOUT` elapsed.
    fn expire_banner(&mut self, now: Instant) {
        let Some((msg, _)) = &self.banner else {
            self.banner_seen = None;
            return;
        };
        match &self.banner_seen {
            Some((seen, at)) if seen == msg => {
                if now.saturating_duration_since(*at) >= BANNER_TIMEOUT {
                    self.banner = None;
                    self.banner_seen = None;
                }
            }
            _ => self.banner_seen = Some((msg.clone(), now)),
        }
    }

    /// Handle a key while the help overlay is open; returns true if consumed.
    fn help_key(&mut self, code: KeyCode) -> bool {
        if !self.help {
            return false;
        }
        if matches!(code, KeyCode::Esc | KeyCode::Char('?') | KeyCode::Char('q')) {
            self.help = false;
        }
        true
    }

    async fn refresh(&mut self, conn: &mut Conn) -> Result<()> {
        let status: DaemonStatus = conn.call(method::DAEMON_STATUS, json!({})).await?;
        let list: TunnelList = conn.call(method::TUNNEL_LIST, json!({})).await?;
        let now = Instant::now();
        let mut next_rates = HashMap::new();
        for t in &list.tunnels {
            let sample = match self.rates.get(&t.id) {
                Some(prev) => {
                    let dt = now.duration_since(prev.at).as_secs_f64().max(0.05);
                    RateSample {
                        up: t.bytes_up,
                        down: t.bytes_down,
                        up_per_sec: (t.bytes_up.saturating_sub(prev.up) as f64) / dt,
                        down_per_sec: (t.bytes_down.saturating_sub(prev.down) as f64) / dt,
                        at: now,
                    }
                }
                None => RateSample {
                    up: t.bytes_up,
                    down: t.bytes_down,
                    up_per_sec: 0.0,
                    down_per_sec: 0.0,
                    at: now,
                },
            };
            next_rates.insert(t.id, sample);
        }
        self.rates = next_rates;
        self.status = Some(status);
        self.tunnels = list.tunnels;
        if self.tunnels.is_empty() {
            self.table_state.select(None);
        } else {
            let idx = self
                .table_state
                .selected()
                .unwrap_or(0)
                .min(self.tunnels.len() - 1);
            self.table_state.select(Some(idx));
        }
        Ok(())
    }

    fn selected(&self) -> Option<&TunnelInfo> {
        self.table_state
            .selected()
            .and_then(|i| self.tunnels.get(i))
    }

    fn move_selection(&mut self, delta: isize) {
        if self.tunnels.is_empty() {
            self.table_state.select(None);
            return;
        }
        let cur = self.table_state.selected().unwrap_or(0) as isize;
        let next = (cur + delta).rem_euclid(self.tunnels.len() as isize) as usize;
        self.table_state.select(Some(next));
    }
}

struct TerminalGuard;

impl Drop for TerminalGuard {
    fn drop(&mut self) {
        let _ = disable_raw_mode();
        let _ = execute!(io::stdout(), LeaveAlternateScreen);
    }
}

pub async fn run(ctx: &Ctx) -> Result<()> {
    let mut conn = ctx.connect().await?;
    let mut app = App::new();
    app.refresh(&mut conn).await?;

    enable_raw_mode()?;
    let _guard = TerminalGuard;
    let mut stdout = io::stdout();
    execute!(stdout, EnterAlternateScreen)?;
    let backend = CrosstermBackend::new(stdout);
    let mut terminal = Terminal::new(backend)?;

    let tick_rate = Duration::from_millis(500);
    let mut last_tick = Instant::now();

    loop {
        app.expire_banner(Instant::now());
        terminal.draw(|f| draw(f, &mut app))?;

        let timeout = tick_rate.saturating_sub(last_tick.elapsed());
        if event::poll(timeout)?
            && let Event::Key(key) = event::read()?
        {
            if key.kind != KeyEventKind::Press {
                continue;
            }
            if key.modifiers.contains(KeyModifiers::CONTROL) && key.code == KeyCode::Char('c') {
                break;
            }

            if app.help_key(key.code) {
                continue;
            }

            // If file preview is currently displayed, any navigation key dismisses it.
            if let Some(s) = &mut app.sftp
                && s.preview.is_some()
            {
                if matches!(
                    key.code,
                    KeyCode::Esc
                        | KeyCode::Enter
                        | KeyCode::Char('q')
                        | KeyCode::Char('v')
                        | KeyCode::Char(' ')
                ) {
                    s.preview = None;
                }
                continue;
            }

            // Pending y/N confirmation consumes the key.
            if let Some(c) = app.confirm.take() {
                if confirm_accepts(key.code) {
                    match c {
                        Confirm::DeleteEntry(e) => delete_sftp_entry(&mut conn, &mut app, e).await,
                        Confirm::CloseTunnel { id, .. } => {
                            close_tunnel(&mut conn, &mut app, id).await
                        }
                    }
                } else {
                    app.banner = Some(("Cancelled".into(), false));
                }
                continue;
            }

            // If prompt is open, route typing to prompt.
            if let Some((kind, mut input)) = app.prompt.take() {
                match key.code {
                    KeyCode::Esc => {}
                    KeyCode::Enter => {
                        let line = input.trim().to_string();
                        if !line.is_empty() {
                            handle_prompt_submit(&mut conn, &mut app, kind, &line).await;
                            // A host-key prompt leaves the alternate screen; repaint fully.
                            let _ = terminal.clear();
                            let _ = app.refresh(&mut conn).await;
                        }
                    }
                    KeyCode::Backspace => {
                        input.pop();
                        app.prompt = Some((kind, input));
                    }
                    KeyCode::Char(c) => {
                        input.push(c);
                        app.prompt = Some((kind, input));
                    }
                    _ => {
                        app.prompt = Some((kind, input));
                    }
                }
                continue;
            }

            // Global view switching
            match key.code {
                KeyCode::Char('?') => {
                    app.help = true;
                    continue;
                }
                KeyCode::Tab => {
                    app.view = match app.view {
                        ActiveView::Switchboard => {
                            if app.sftp.is_none() {
                                if let Some(host) = app
                                    .status
                                    .as_ref()
                                    .and_then(|s| s.sessions.first().map(|x| x.host.clone()))
                                {
                                    switch_to_sftp_host(&mut conn, &mut app, &host).await;
                                } else {
                                    app.prompt = Some((PromptKind::SftpHost, String::new()));
                                }
                            }
                            ActiveView::Files
                        }
                        ActiveView::Files => ActiveView::Switchboard,
                    };
                    continue;
                }
                KeyCode::Char('1') => {
                    app.view = ActiveView::Switchboard;
                    continue;
                }
                KeyCode::Char('2') => {
                    if app.sftp.is_none() {
                        if let Some(host) = app
                            .status
                            .as_ref()
                            .and_then(|s| s.sessions.first().map(|x| x.host.clone()))
                        {
                            switch_to_sftp_host(&mut conn, &mut app, &host).await;
                        } else {
                            app.prompt = Some((PromptKind::SftpHost, String::new()));
                        }
                    }
                    app.view = ActiveView::Files;
                    continue;
                }
                _ => {}
            }

            // View-specific keys
            match app.view {
                ActiveView::Switchboard => match key.code {
                    KeyCode::Char('q') | KeyCode::Esc => break,
                    KeyCode::Down | KeyCode::Char('j') => app.move_selection(1),
                    KeyCode::Up | KeyCode::Char('k') => app.move_selection(-1),
                    KeyCode::Char('n') => app.prompt = Some((PromptKind::Local, String::new())),
                    KeyCode::Char('s') => app.prompt = Some((PromptKind::Dynamic, String::new())),
                    KeyCode::Char('r') => app.prompt = Some((PromptKind::Remote, String::new())),
                    KeyCode::Char('d') | KeyCode::Delete => {
                        if let Some(t) = app.selected() {
                            let id = t.id;
                            if let Some(c) = tunnel_close_confirm(t) {
                                app.banner = Some((c.message(), true));
                                app.confirm = Some(c);
                            } else {
                                close_tunnel(&mut conn, &mut app, id).await;
                            }
                        }
                    }
                    _ => {}
                },
                ActiveView::Files => match key.code {
                    KeyCode::Char('q') | KeyCode::Esc => break,
                    KeyCode::Char('h') => app.prompt = Some((PromptKind::SftpHost, String::new())),
                    KeyCode::Char('m') => app.prompt = Some((PromptKind::SftpMkdir, String::new())),
                    KeyCode::Down | KeyCode::Char('j') => {
                        if let Some(s) = &mut app.sftp {
                            s.move_selection(1);
                        }
                    }
                    KeyCode::Up | KeyCode::Char('k') => {
                        if let Some(s) = &mut app.sftp {
                            s.move_selection(-1);
                        }
                    }
                    KeyCode::Backspace => {
                        if let Some(s) = &app.sftp {
                            let host = s.host.clone();
                            let cur = s.current_path.clone();
                            let parent = parent_directory(&cur);
                            load_sftp_path(&mut conn, &mut app, &host, &parent).await;
                        }
                    }
                    KeyCode::Enter => {
                        if let Some(s) = &app.sftp
                            && let Some(e) = s.selected_entry().cloned()
                        {
                            let host = s.host.clone();
                            if e.is_dir {
                                load_sftp_path(&mut conn, &mut app, &host, &e.path).await;
                            } else {
                                open_sftp_preview(&mut conn, &mut app, &host, &e.path, &e.name)
                                    .await;
                            }
                        }
                    }
                    KeyCode::Char('v') => {
                        if let Some(s) = &app.sftp
                            && let Some(e) = s.selected_entry().cloned()
                        {
                            let host = s.host.clone();
                            open_sftp_preview(&mut conn, &mut app, &host, &e.path, &e.name).await;
                        }
                    }
                    KeyCode::Char('d') | KeyCode::Delete => {
                        if let Some(e) = app.sftp.as_ref().and_then(|s| s.selected_entry().cloned())
                        {
                            let c = Confirm::DeleteEntry(e);
                            app.banner = Some((c.message(), true));
                            app.confirm = Some(c);
                        }
                    }
                    _ => {}
                },
            }
        }
        if last_tick.elapsed() >= tick_rate {
            if let Err(e) = app.refresh(&mut conn).await {
                app.banner = Some((format!("Refresh failed: {e:#}"), true));
            }
            last_tick = Instant::now();
        }
    }
    Ok(())
}

async fn close_tunnel(conn: &mut Conn, app: &mut App, id: u64) {
    match conn
        .call::<TunnelInfo>(method::TUNNEL_DOWN, json!({"id": id}))
        .await
    {
        Ok(closed) => {
            app.banner = Some((
                format!(
                    "Closed tunnel {} ({}:{})",
                    closed.id, closed.bind, closed.local_port
                ),
                false,
            ));
        }
        Err(e) => app.banner = Some((format!("Error: {e}"), true)),
    }
    let _ = app.refresh(conn).await;
}

async fn delete_sftp_entry(conn: &mut Conn, app: &mut App, e: SftpEntry) {
    let Some(s) = &app.sftp else { return };
    let host = s.host.clone();
    let cur_path = s.current_path.clone();
    let remove_params = SftpRemoveParams {
        host: host.clone(),
        path: e.path.clone(),
        is_dir: e.is_dir,
        identity: None,
        trust_host_key: None,
        key_passphrase: None,
        recursive: false,
    };
    match conn
        .call::<serde_json::Value>(method::SFTP_REMOVE, &remove_params)
        .await
    {
        Ok(_) => {
            app.banner = Some((format!("Deleted {} ({})", e.name, e.path), false));
            load_sftp_path(conn, app, &host, &cur_path).await;
        }
        Err(err) => app.banner = Some((format!("Delete failed: {err}"), true)),
    }
}

fn parent_directory(p: &str) -> String {
    if p == "/" || p == "." {
        return "..".into();
    }
    let p_clean = p.trim_end_matches('/');
    match p_clean.rsplit_once('/') {
        Some(("", _)) => "/".into(),
        Some((parent, _)) => parent.to_string(),
        None => "..".into(),
    }
}

async fn handle_prompt_submit(conn: &mut Conn, app: &mut App, kind: PromptKind, line: &str) {
    match kind {
        PromptKind::Local | PromptKind::Dynamic | PromptKind::Remote => {
            match submit_tunnel_prompt(conn, kind, line).await {
                Ok(r) => {
                    app.banner = Some((
                        format!(
                            "Tunnel {} ({}) active on {}:{}",
                            r.tunnel.id,
                            r.tunnel.kind.flag(),
                            r.tunnel.bind,
                            r.tunnel.local_port
                        ),
                        false,
                    ));
                }
                Err(e) => {
                    app.banner = Some((format!("Error: {e:#}"), true));
                }
            }
        }
        PromptKind::SftpHost => {
            switch_to_sftp_host(conn, app, line).await;
        }
        PromptKind::SftpMkdir => {
            if let Some(sftp) = &app.sftp {
                let host = sftp.host.clone();
                let cur = sftp.current_path.clone();
                let dir_path = format!("{}/{}", cur.trim_end_matches('/'), line);
                let p = SftpMkdirParams {
                    host: host.clone(),
                    path: dir_path.clone(),
                    identity: None,
                    trust_host_key: None,
                    key_passphrase: None,
                    parents: false,
                };
                match conn.call::<serde_json::Value>(method::SFTP_MKDIR, &p).await {
                    Ok(_) => {
                        app.banner = Some((format!("Created directory {dir_path}"), false));
                        load_sftp_path(conn, app, &host, &cur).await;
                    }
                    Err(e) => {
                        app.banner = Some((format!("Mkdir failed: {e}"), true));
                    }
                }
            }
        }
    }
}

async fn switch_to_sftp_host(conn: &mut Conn, app: &mut App, host: &str) {
    let p = SftpListParams {
        host: host.to_string(),
        path: ".".into(),
        identity: None,
        trust_host_key: None,
        key_passphrase: None,
    };
    match conn.call::<SftpListResult>(method::SFTP_LIST, &p).await {
        Ok(res) => {
            let mut state = SftpState::new(host.to_string());
            state.update_entries(res);
            app.sftp = Some(state);
            app.view = ActiveView::Files;
            app.banner = Some((format!("Connected SFTP to {host}"), false));
        }
        Err(e) => {
            app.banner = Some((format!("SFTP connect failed: {e}"), true));
        }
    }
}

async fn load_sftp_path(conn: &mut Conn, app: &mut App, host: &str, path: &str) {
    let p = SftpListParams {
        host: host.to_string(),
        path: path.to_string(),
        identity: None,
        trust_host_key: None,
        key_passphrase: None,
    };
    match conn.call::<SftpListResult>(method::SFTP_LIST, &p).await {
        Ok(res) => {
            if let Some(s) = &mut app.sftp {
                s.current_path = path.to_string();
                s.update_entries(res);
            }
        }
        Err(e) => {
            app.banner = Some((format!("Directory listing failed: {e}"), true));
        }
    }
}

async fn open_sftp_preview(conn: &mut Conn, app: &mut App, host: &str, path: &str, name: &str) {
    let p = SftpReadParams {
        host: host.to_string(),
        path: path.to_string(),
        offset: 0,
        length: 8192,
        identity: None,
        trust_host_key: None,
        key_passphrase: None,
    };
    match conn.call::<SftpReadResult>(method::SFTP_READ, &p).await {
        Ok(res) => {
            let decoded = Base64::decode_vec(&res.data_base64).unwrap_or_default();
            let preview_text = String::from_utf8_lossy(&decoded).to_string();
            let suffix = if res.eof {
                ""
            } else {
                "\n\n[... preview truncated to 8KB ...]"
            };
            if let Some(s) = &mut app.sftp {
                s.preview = Some((name.to_string(), format!("{preview_text}{suffix}")));
            }
        }
        Err(e) => {
            app.banner = Some((format!("File read failed: {e}"), true));
        }
    }
}

async fn submit_tunnel_prompt(
    conn: &mut Conn,
    kind: PromptKind,
    input: &str,
) -> Result<TunnelUpResult> {
    let parts: Vec<&str> = input.split_whitespace().collect();
    let params = match kind {
        PromptKind::Local => {
            if parts.len() < 2 {
                anyhow::bail!("usage: <host> <[remote_host:]remote_port> [local_port]");
            }
            let (remote_host, remote_port) = parse_remote(parts[1])?;
            let local_port = match parts.get(2) {
                Some(p) => Some(parse_port(p)?),
                None => Some(remote_port),
            };
            TunnelUpParams {
                kind: TunnelKind::Local,
                host: parts[0].into(),
                remote_host,
                remote_port,
                local_port,
                bind: "127.0.0.1".into(),
                strict_port: false,
                persist: true,
                identity: None,
                trust_host_key: None,
                key_passphrase: None,
            }
        }
        PromptKind::Dynamic => {
            if parts.is_empty() {
                anyhow::bail!("usage: <host> [local_port]");
            }
            let local_port = match parts.get(1) {
                Some(p) => Some(parse_port(p)?),
                None => Some(1080),
            };
            TunnelUpParams {
                kind: TunnelKind::Dynamic,
                host: parts[0].into(),
                remote_host: "socks5".into(),
                remote_port: 0,
                local_port,
                bind: "127.0.0.1".into(),
                strict_port: false,
                persist: true,
                identity: None,
                trust_host_key: None,
                key_passphrase: None,
            }
        }
        PromptKind::Remote => {
            if parts.len() < 3 {
                anyhow::bail!("usage: <host> <[remote_bind:]remote_port> <local_port>");
            }
            let (remote_host, remote_port) = parse_remote(parts[1])?;
            let local_port = parse_port(parts[2])?;
            TunnelUpParams {
                kind: TunnelKind::Remote,
                host: parts[0].into(),
                remote_host,
                remote_port,
                local_port: Some(local_port),
                bind: "127.0.0.1".into(),
                strict_port: false,
                persist: true,
                identity: None,
                trust_host_key: None,
                key_passphrase: None,
            }
        }
        _ => unreachable!(),
    };
    tunnel_up_with(conn, params, confirm_host_key_suspended).await
}

/// Asks the user to confirm an unknown host key on the plain terminal: leaves
/// raw mode and the alternate screen (cursor shown) for the prompt, then
/// restores the TUI. The blocking stdin read runs on the blocking pool so the
/// (current-thread) runtime is not stalled.
async fn confirm_host_key_suspended(d: serde_json::Value) -> Result<bool> {
    let _ = disable_raw_mode();
    let _ = execute!(io::stdout(), LeaveAlternateScreen, Show);
    let answer = tokio::task::spawn_blocking(move || confirm_host_key(&d))
        .await
        .map_err(|e| anyhow::anyhow!("host key prompt failed: {e}"))
        .and_then(|r| r);
    // The TUI keeps the cursor hidden.
    let _ = execute!(io::stdout(), EnterAlternateScreen, Hide);
    let _ = enable_raw_mode();
    answer
}

fn draw(f: &mut Frame, app: &mut App) {
    let chunks = Layout::default()
        .direction(Direction::Vertical)
        .constraints([
            Constraint::Length(3),
            Constraint::Min(9),
            Constraint::Length(8),
            Constraint::Length(2),
        ])
        .split(f.area());

    draw_header(f, app, chunks[0]);
    match app.view {
        ActiveView::Switchboard => {
            draw_tunnels(f, app, chunks[1]);
            draw_bottom(f, app, chunks[2]);
        }
        ActiveView::Files => {
            draw_sftp(f, app, chunks[1], chunks[2]);
        }
    }
    draw_footer(f, app, chunks[3]);

    if let Some((kind, text)) = &app.prompt {
        draw_prompt(f, *kind, text);
    }

    if let Some((title, content)) = app.sftp.as_ref().and_then(|s| s.preview.as_ref()) {
        draw_file_preview(f, title, content);
    }

    if app.help {
        draw_help(f);
    }
}

const HELP_LINES: &[&str] = &[
    "?          Toggle this help",
    "q / Esc    Detach (leave daemon running)",
    "Ctrl-C     Detach",
    "Tab        Switch view",
    "1 / 2      Switchboard / Files",
    "j,k / ↓,↑  Move selection",
    "n          New local forward (Switchboard)",
    "s          New SOCKS proxy (Switchboard)",
    "r          New remote forward (Switchboard)",
    "d / Del    Delete selected",
    "Enter      Open directory (Files)",
    "v          Preview file (Files)",
    "h / m      Change host / mkdir (Files)",
];

fn draw_help(f: &mut Frame) {
    let area = centered_rect(60, HELP_LINES.len() as u16 + 2, f.area());
    f.render_widget(Clear, area);
    let lines: Vec<Line> = HELP_LINES.iter().map(|l| Line::from(*l)).collect();
    let block = Block::default()
        .borders(Borders::ALL)
        .title(" Help (any of ? / Esc / q closes) ");
    f.render_widget(Paragraph::new(lines).block(block), area);
}

fn draw_header(f: &mut Frame, app: &App, area: Rect) {
    let daemon_line = match &app.status {
        Some(s) => format!(
            "  daemon v{} (pid {}) | up {}s | sessions: {} | tunnels: {}",
            s.version,
            s.pid,
            s.uptime_secs,
            s.sessions.len(),
            s.tunnels,
        ),
        None => "  Connecting to termaxald...".to_string(),
    };

    let tab_switchboard = if app.view == ActiveView::Switchboard {
        Span::styled(
            " [1] Switchboard ",
            Style::default()
                .fg(Color::Black)
                .bg(Color::Cyan)
                .add_modifier(Modifier::BOLD),
        )
    } else {
        Span::styled(" [1] Switchboard ", Style::default().fg(Color::DarkGray))
    };

    let tab_files = if app.view == ActiveView::Files {
        Span::styled(
            " [2] SFTP Files ",
            Style::default()
                .fg(Color::Black)
                .bg(Color::Cyan)
                .add_modifier(Modifier::BOLD),
        )
    } else {
        Span::styled(" [2] SFTP Files ", Style::default().fg(Color::DarkGray))
    };

    let line = Line::from(vec![
        Span::styled(
            " TERMAXAL ",
            Style::default()
                .fg(Color::Black)
                .bg(Color::Cyan)
                .add_modifier(Modifier::BOLD),
        ),
        Span::raw(" "),
        tab_switchboard,
        Span::raw(" "),
        tab_files,
        Span::raw(" "),
        Span::styled(daemon_line, Style::default().fg(Color::Gray)),
    ]);
    let block = Block::default()
        .borders(Borders::ALL)
        .title(" Workspace Navigation ");
    f.render_widget(Paragraph::new(line).block(block), area);
}

fn draw_tunnels(f: &mut Frame, app: &mut App, area: Rect) {
    let header = Row::new([
        "ID",
        "MODE",
        "LOCAL",
        "VIA HOST",
        "REMOTE TARGET",
        "LEASES",
        "CONNS",
        "UP",
        "DOWN",
        "RATE (↑/↓)",
    ])
    .style(
        Style::default()
            .fg(Color::Cyan)
            .add_modifier(Modifier::BOLD),
    );

    let rows: Vec<Row> = app
        .tunnels
        .iter()
        .map(|t| {
            let remote = match t.kind {
                TunnelKind::Dynamic => "SOCKS5 (*:*)".to_string(),
                _ => format!("{}:{}", t.remote_host, t.remote_port),
            };
            let leases = if t.persistent_leases > 0 {
                format!("{}({}p)", t.leases, t.persistent_leases)
            } else {
                t.leases.to_string()
            };
            let rate = match app.rates.get(&t.id) {
                Some(r) if r.up_per_sec >= 1.0 || r.down_per_sec >= 1.0 => format!(
                    "{}/s ↑  {}/s ↓",
                    human_bytes(r.up_per_sec as u64),
                    human_bytes(r.down_per_sec as u64)
                ),
                _ => "idle".into(),
            };
            Row::new([
                t.id.to_string(),
                t.kind.flag().to_string(),
                format!("{}:{}", t.bind, t.local_port),
                t.alias.clone(),
                remote,
                leases,
                format!("{}/{}", t.active_connections, t.total_connections),
                human_bytes(t.bytes_up),
                human_bytes(t.bytes_down),
                rate,
            ])
        })
        .collect();

    let widths = [
        Constraint::Length(4),
        Constraint::Length(6),
        Constraint::Length(18),
        Constraint::Length(18),
        Constraint::Length(20),
        Constraint::Length(8),
        Constraint::Length(8),
        Constraint::Length(9),
        Constraint::Length(9),
        Constraint::Min(14),
    ];

    let table = Table::new(rows, widths)
        .header(header)
        .block(
            Block::default()
                .borders(Borders::ALL)
                .title(" Port Forwarding & Proxy Switchboard "),
        )
        .row_highlight_style(
            Style::default()
                .bg(Color::DarkGray)
                .fg(Color::White)
                .add_modifier(Modifier::BOLD),
        )
        .highlight_symbol("▸ ");

    f.render_stateful_widget(table, area, &mut app.table_state);
}

fn draw_bottom(f: &mut Frame, app: &App, area: Rect) {
    let cols = Layout::default()
        .direction(Direction::Horizontal)
        .constraints([Constraint::Percentage(48), Constraint::Percentage(52)])
        .split(area);

    let session_rows: Vec<Row> = app
        .status
        .as_ref()
        .map(|s| {
            s.sessions
                .iter()
                .map(|x| {
                    Row::new([
                        x.host.clone(),
                        if x.connected { "connected" } else { "closed" }.into(),
                        x.channels_opened.to_string(),
                    ])
                })
                .collect()
        })
        .unwrap_or_default();

    let sessions = Table::new(
        session_rows,
        [
            Constraint::Min(20),
            Constraint::Length(11),
            Constraint::Length(8),
        ],
    )
    .header(
        Row::new(["SSH SESSION", "STATE", "CHANS"]).style(
            Style::default()
                .fg(Color::Cyan)
                .add_modifier(Modifier::BOLD),
        ),
    )
    .block(
        Block::default()
            .borders(Borders::ALL)
            .title(" Multiplexed SSH Pool "),
    );
    f.render_widget(sessions, cols[0]);

    let detail_lines = match app.selected() {
        Some(t) => {
            let usage = match t.kind {
                TunnelKind::Dynamic => format!(
                    "SOCKS5 proxy ready:  curl --socks5-hostname {}:{} https://example.com",
                    t.bind, t.local_port
                ),
                TunnelKind::Local => format!(
                    "Local endpoint:  {}:{}  ->  {}  ->  {}:{}",
                    t.bind, t.local_port, t.host, t.remote_host, t.remote_port
                ),
                TunnelKind::Remote => format!(
                    "Remote listener on {}:  {}:{}  ->  local {}:{}",
                    t.host, t.remote_host, t.remote_port, t.bind, t.local_port
                ),
            };
            let mut v = vec![
                Line::from(usage),
                Line::from(format!(
                    "Connections: {} active / {} total ({} failed)",
                    t.active_connections, t.total_connections, t.failed_connections
                )),
            ];
            if let Some(err) = &t.last_error {
                v.push(Line::from(Span::styled(
                    format!("Last error: {err}"),
                    Style::default().fg(Color::LightRed),
                )));
            }
            v
        }
        None => vec![
            Line::from("No active tunnels. Press [n] for -L, [s] for -D SOCKS5, or [r] for -R."),
            Line::from("Tunnels stay alive in termaxald when you quit the TUI with [q]."),
        ],
    };
    let details = Paragraph::new(detail_lines)
        .wrap(Wrap { trim: true })
        .block(
            Block::default()
                .borders(Borders::ALL)
                .title(" Selected Tunnel & Usage "),
        );
    f.render_widget(details, cols[1]);
}

fn draw_sftp(f: &mut Frame, app: &mut App, table_area: Rect, detail_area: Rect) {
    let sftp = match &mut app.sftp {
        Some(s) => s,
        None => {
            let p = Paragraph::new(
                "No SFTP session active. Press [h] to connect to a host, or [Tab] to return to Switchboard.",
            )
            .block(Block::default().borders(Borders::ALL).title(" SFTP File Browser "));
            f.render_widget(p, table_area);
            return;
        }
    };

    let header_title = format!(" SFTP Files: {} ({}) ", sftp.host, sftp.canonical_path);
    let header = Row::new(["PERMS", "SIZE", "MODIFIED", "NAME"]).style(
        Style::default()
            .fg(Color::Cyan)
            .add_modifier(Modifier::BOLD),
    );

    let rows: Vec<Row> = sftp
        .entries
        .iter()
        .map(|e| {
            let kind_char = if e.is_dir {
                'd'
            } else if e.is_symlink {
                'l'
            } else {
                '-'
            };
            let perms = match e.permissions {
                Some(p) => format!("{}{:03o}", kind_char, p & 0o777),
                None => format!("{kind_char}rw-r--r--"),
            };
            let size = if e.is_dir {
                "-".to_string()
            } else {
                human_bytes(e.size)
            };
            let name_style = if e.is_dir {
                Style::default()
                    .fg(Color::LightBlue)
                    .add_modifier(Modifier::BOLD)
            } else {
                Style::default().fg(Color::White)
            };
            let name = if e.is_dir {
                format!("{}/", e.name)
            } else {
                e.name.clone()
            };
            Row::new([
                Span::raw(perms),
                Span::raw(size),
                Span::raw(format_time(e.modified)),
                Span::styled(name, name_style),
            ])
        })
        .collect();

    let widths = [
        Constraint::Length(12),
        Constraint::Length(12),
        Constraint::Length(16),
        Constraint::Min(20),
    ];

    let table = Table::new(rows, widths)
        .header(header)
        .block(Block::default().borders(Borders::ALL).title(header_title))
        .row_highlight_style(
            Style::default()
                .bg(Color::DarkGray)
                .fg(Color::White)
                .add_modifier(Modifier::BOLD),
        )
        .highlight_symbol("▸ ");

    f.render_stateful_widget(table, table_area, &mut sftp.table_state);

    let detail_lines = match sftp.selected_entry() {
        Some(e) => {
            let kind_str = if e.is_dir {
                "Directory"
            } else if e.is_symlink {
                "Symlink"
            } else {
                "Regular File"
            };
            vec![
                Line::from(vec![
                    Span::styled("Selected: ", Style::default().fg(Color::Cyan)),
                    Span::styled(&e.path, Style::default().add_modifier(Modifier::BOLD)),
                ]),
                Line::from(format!(
                    "Type: {} | Size: {} bytes ({}) | Permissions: {:o}",
                    kind_str,
                    e.size,
                    human_bytes(e.size),
                    e.permissions.unwrap_or(0)
                )),
                Line::from(Span::styled(
                    "[Enter] open/view  |  [Backspace] parent dir  |  [v] preview  |  [m] mkdir  |  [d] delete",
                    Style::default().fg(Color::DarkGray),
                )),
            ]
        }
        None => vec![
            Line::from("Directory is empty."),
            Line::from(Span::styled(
                "[Backspace] parent dir  |  [m] mkdir  |  [h] switch host",
                Style::default().fg(Color::DarkGray),
            )),
        ],
    };

    let details = Paragraph::new(detail_lines)
        .wrap(Wrap { trim: true })
        .block(
            Block::default()
                .borders(Borders::ALL)
                .title(" File Details "),
        );
    f.render_widget(details, detail_area);
}

fn draw_footer(f: &mut Frame, app: &App, area: Rect) {
    let mut spans = match app.view {
        ActiveView::Switchboard => vec![
            Span::styled(
                " [Tab/2]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" SFTP  "),
            Span::styled(
                "[n]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" -L  "),
            Span::styled(
                "[s]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" -D SOCKS  "),
            Span::styled(
                "[r]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" -R  "),
            Span::styled(
                "[d]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" Close  "),
            Span::styled(
                "[j/k]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" Select  "),
            Span::styled(
                "[q]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" Detach"),
        ],
        ActiveView::Files => vec![
            Span::styled(
                " [Tab/1]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" Switchboard  "),
            Span::styled(
                "[Enter]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" Open  "),
            Span::styled(
                "[Backspace]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" Up  "),
            Span::styled(
                "[h]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" Host  "),
            Span::styled(
                "[m]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" Mkdir  "),
            Span::styled(
                "[v]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" Preview  "),
            Span::styled(
                "[d]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" Delete  "),
            Span::styled(
                "[q]",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(" Detach"),
        ],
    };
    if let Some((msg, is_err)) = &app.banner {
        let (prefix, color) = banner_status_style(*is_err);
        spans.push(Span::raw("   |   "));
        spans.push(Span::styled(
            format!("{prefix} {msg}"),
            Style::default().fg(color),
        ));
    }
    f.render_widget(
        Paragraph::new(Line::from(spans)).alignment(Alignment::Left),
        area,
    );
}

fn draw_prompt(f: &mut Frame, kind: PromptKind, text: &str) {
    let area = centered_rect(72, 6, f.area());
    f.render_widget(Clear, area);
    let lines = vec![
        Line::from(Span::styled(
            kind.placeholder(),
            Style::default().fg(Color::DarkGray),
        )),
        Line::from(vec![
            Span::styled(
                "> ",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(text),
            Span::styled("█", Style::default().fg(Color::Cyan)),
        ]),
        Line::from(Span::styled(
            "Enter to confirm, Esc to cancel",
            Style::default().fg(Color::DarkGray),
        )),
    ];
    let block = Block::default()
        .borders(Borders::ALL)
        .border_style(Style::default().fg(Color::Cyan))
        .title(kind.title());
    f.render_widget(Paragraph::new(lines).block(block), area);
}

fn draw_file_preview(f: &mut Frame, title: &str, content: &str) {
    let area = centered_rect(80, 20, f.area());
    f.render_widget(Clear, area);
    let block = Block::default()
        .borders(Borders::ALL)
        .border_style(Style::default().fg(Color::Yellow))
        .title(format!(" File Preview: {title} (Esc or Enter to close) "));
    let p = Paragraph::new(content.to_string())
        .block(block)
        .wrap(Wrap { trim: false });
    f.render_widget(p, area);
}

fn banner_status_style(is_err: bool) -> (&'static str, Color) {
    if is_err {
        ("[ERR]", Color::LightRed)
    } else {
        ("[OK]", Color::LightGreen)
    }
}

fn centered_rect(percent_x: u16, height: u16, r: Rect) -> Rect {
    let y = r.y + r.height.saturating_sub(height) / 2;
    // u32 math: `width * percent` overflows u16 on terminals wider than ~819 columns.
    let w = u32::from(r.width) * u32::from(percent_x) / 100;
    // Clamp before centering so the popup never extends past the right edge.
    let w = w.max(20).min(u32::from(r.width)) as u16;
    let x = r.x + (r.width - w) / 2;
    Rect::new(x, y, w, height.min(r.height))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn parent_directory_walks_up() {
        assert_eq!(parent_directory("/srv/www"), "/srv");
        assert_eq!(parent_directory("/srv/www/"), "/srv");
        assert_eq!(parent_directory("/srv"), "/");
        assert_eq!(parent_directory("a/b"), "a");
        assert_eq!(parent_directory("a"), "..");
        assert_eq!(parent_directory("."), "..");
        assert_eq!(parent_directory("/"), "..");
    }

    fn assert_centered_within(r: Rect, outer: Rect) {
        assert!(
            r.x >= outer.x && r.right() <= outer.right(),
            "{r:?} in {outer:?}"
        );
        assert!(
            r.y >= outer.y && r.bottom() <= outer.bottom(),
            "{r:?} in {outer:?}"
        );
        let left = r.x - outer.x;
        let right = outer.right() - r.right();
        assert!(
            left.abs_diff(right) <= 1,
            "not centered: {r:?} in {outer:?}"
        );
    }

    #[test]
    fn centered_rect_typical() {
        let outer = Rect::new(0, 0, 100, 40);
        let r = centered_rect(80, 20, outer);
        assert_eq!((r.width, r.height), (80, 20));
        assert_centered_within(r, outer);
    }

    #[test]
    fn centered_rect_enforces_min_width_and_stays_centered() {
        // 50% of 30 = 15, widened to the 20-column minimum.
        let outer = Rect::new(5, 2, 30, 10);
        let r = centered_rect(50, 6, outer);
        assert_eq!(r.width, 20);
        assert_centered_within(r, outer);
    }

    #[test]
    fn centered_rect_clamps_to_tiny_areas() {
        let outer = Rect::new(0, 0, 10, 3);
        let r = centered_rect(80, 20, outer);
        assert_eq!((r.width, r.height), (10, 3));
        assert_centered_within(r, outer);
    }

    #[test]
    fn centered_rect_wide_terminal_does_not_saturate() {
        let outer = Rect::new(0, 0, 1000, 50);
        let r = centered_rect(80, 20, outer);
        assert_eq!(r.width, 800);
        assert_centered_within(r, outer);
    }

    #[test]
    fn banner_status_has_text_prefix_for_ok_and_error() {
        let (err_prefix, err_color) = banner_status_style(true);
        let (ok_prefix, ok_color) = banner_status_style(false);
        assert_eq!(err_prefix, "[ERR]");
        assert_eq!(ok_prefix, "[OK]");
        assert_ne!(err_prefix, ok_prefix);
        assert_eq!(err_color, Color::LightRed);
        assert_eq!(ok_color, Color::LightGreen);
    }

    #[test]
    fn banner_expires_after_timeout() {
        let mut app = App::new();
        let t0 = Instant::now();
        app.banner = Some(("Error: x".into(), true));
        app.expire_banner(t0);
        assert!(app.banner.is_some());
        app.expire_banner(t0 + BANNER_TIMEOUT - Duration::from_millis(1));
        assert!(app.banner.is_some());
        app.expire_banner(t0 + BANNER_TIMEOUT);
        assert!(app.banner.is_none());
    }

    #[test]
    fn new_banner_restarts_timer() {
        let mut app = App::new();
        let t0 = Instant::now();
        app.banner = Some(("a".into(), true));
        app.expire_banner(t0);
        let t1 = t0 + BANNER_TIMEOUT - Duration::from_millis(1);
        app.banner = Some(("b".into(), true));
        app.expire_banner(t1);
        app.expire_banner(t1 + Duration::from_secs(1));
        assert!(app.banner.is_some());
    }

    #[test]
    fn help_toggle_consumes_keys_only_when_open() {
        let mut app = App::new();
        assert!(!app.help_key(KeyCode::Char('q')));
        app.help = true;
        assert!(app.help_key(KeyCode::Char('x')));
        assert!(app.help);
        assert!(app.help_key(KeyCode::Char('?')));
        assert!(!app.help);
    }
}

#[cfg(test)]
mod confirm_tests {
    use super::*;

    fn tunnel(active: u64) -> TunnelInfo {
        serde_json::from_value(json!({
            "id": 7, "kind": "local", "host": "u@h:22", "alias": "h",
            "remote_host": "localhost", "remote_port": 80, "bind": "127.0.0.1",
            "local_port": 8080, "port_reassigned": false, "leases": 1,
            "persistent_leases": 0, "active_connections": active,
            "total_connections": active, "failed_connections": 0,
            "bytes_up": 0, "bytes_down": 0, "created_at": 0
        }))
        .unwrap()
    }

    #[test]
    fn only_y_accepts() {
        assert!(confirm_accepts(KeyCode::Char('y')));
        assert!(confirm_accepts(KeyCode::Char('Y')));
        for k in [
            KeyCode::Char('n'),
            KeyCode::Enter,
            KeyCode::Esc,
            KeyCode::Char('d'),
            KeyCode::Char('q'),
        ] {
            assert!(!confirm_accepts(k));
        }
    }

    #[test]
    fn tunnel_close_confirms_only_with_active_connections() {
        assert!(tunnel_close_confirm(&tunnel(0)).is_none());
        let c = tunnel_close_confirm(&tunnel(3)).unwrap();
        assert!(c.message().contains("3 active"));
    }

    #[test]
    fn delete_message_names_entry() {
        let e: SftpEntry = serde_json::from_value(json!({
            "name": "a.txt", "path": "/x/a.txt", "is_dir": false,
            "is_symlink": false, "size": 1, "modified": 0
        }))
        .unwrap();
        assert!(Confirm::DeleteEntry(e).message().contains("/x/a.txt"));
    }
}

#[cfg(test)]
mod selection_tests {
    use super::*;

    fn entry(name: &str) -> SftpEntry {
        serde_json::from_value(json!({
            "name": name, "path": format!("/x/{name}"), "is_dir": false,
            "is_symlink": false, "size": 1, "modified": 0
        }))
        .unwrap()
    }

    fn listing(names: &[&str]) -> SftpListResult {
        SftpListResult {
            host: "h2".into(),
            path: ".".into(),
            canonical_path: "/x".into(),
            entries: names.iter().map(|n| entry(n)).collect(),
        }
    }

    #[test]
    fn sftp_selection_wraps_in_both_directions() {
        let mut s = SftpState::new("h".into());
        s.update_entries(listing(&["a", "b", "c"]));
        assert_eq!(s.selected_entry().unwrap().name, "a");
        s.move_selection(-1);
        assert_eq!(s.selected_entry().unwrap().name, "c");
        s.move_selection(1);
        assert_eq!(s.selected_entry().unwrap().name, "a");
        s.move_selection(4);
        assert_eq!(s.selected_entry().unwrap().name, "b");
    }

    #[test]
    fn sftp_empty_listing_clears_selection() {
        let mut s = SftpState::new("h".into());
        s.update_entries(listing(&["a"]));
        s.update_entries(listing(&[]));
        assert!(s.selected_entry().is_none());
        s.move_selection(1);
        assert!(s.table_state.selected().is_none());
    }

    #[test]
    fn sftp_update_entries_clamps_selection_and_records_location() {
        let mut s = SftpState::new("h".into());
        s.update_entries(listing(&["a", "b", "c"]));
        s.move_selection(2);
        s.update_entries(listing(&["a", "b"]));
        assert_eq!(s.table_state.selected(), Some(1));
        assert_eq!(s.host, "h2");
        assert_eq!(s.canonical_path, "/x");
    }

    #[test]
    fn tunnel_selection_wraps_and_handles_empty() {
        let mut app = App::new();
        app.move_selection(1);
        assert!(app.selected().is_none());
        app.tunnels = (0..3)
            .map(|i| {
                serde_json::from_value(json!({
                    "id": i, "kind": "local", "host": "u@h:22", "alias": "h",
                    "remote_host": "localhost", "remote_port": 80, "bind": "127.0.0.1",
                    "local_port": 8080, "port_reassigned": false, "leases": 1,
                    "persistent_leases": 0, "active_connections": 0,
                    "total_connections": 0, "failed_connections": 0,
                    "bytes_up": 0, "bytes_down": 0, "created_at": 0
                }))
                .unwrap()
            })
            .collect();
        app.move_selection(-1);
        assert_eq!(app.selected().unwrap().id, 2);
        app.move_selection(1);
        assert_eq!(app.selected().unwrap().id, 0);
    }
}
