// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license
// that can be found in the LICENSE file at the root of the repository.

//! `termaxal` — command-line and interactive TUI frontend for termaxald.

mod tui;
mod update;
#[cfg(windows)]
mod winconsole;

use std::io::{IsTerminal, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Duration;

use anyhow::{Context, Result, anyhow, bail};
use base64ct::{Base64, Encoding};
use clap::{Args, Parser, Subcommand};
use serde_json::{Value, json};
use termaxal_core::error::code;
use termaxal_core::ipc::{Client, ClientError};
use termaxal_core::protocol::{
    DaemonStatus, HandoffCreateParams, HandoffCreateResult, HandoffResolveParams, ReleaseResult,
    SftpCopyParams, SftpCopyResult, SftpListParams, SftpListResult, SftpMkdirParams,
    SftpReadParams, SftpReadResult, SftpRemoveParams, SftpRenameParams, SftpSetstatParams,
    SftpStatParams, SftpStatResult, SftpTarget, SftpWriteParams, SftpWriteResult, ShellInfo,
    ShellList, ShellOpenParams, ShellOpenResult, ShellStreamParams, ShellStreamResult, TunnelInfo,
    TunnelKind, TunnelList, TunnelUpParams, TunnelUpResult, VaultApplyPresetParams, VaultData,
    VaultHost, VaultPreset, VaultPresetForward, VaultStatus, VaultSyncConfig, VaultSyncStatus,
    method,
};
use termaxal_core::{daemon, paths};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

#[derive(Parser)]
#[command(
    name = "termaxal",
    version = env!("TERMAXAL_LONG_VERSION"),
    about = "SSH workspace and universal port router",
    long_about = "Termaxal — SSH workspace, universal port router, and SFTP file manager.\n\n\
                  Copyright (c) 2026 Termaxal Authors. All rights reserved.\n\
                  Confidential and Proprietary. Not for public release or unauthorized distribution."
)]
struct Cli {
    /// Machine-readable JSON output.
    #[arg(long, global = true)]
    json: bool,
    /// Daemon socket path.
    #[arg(long, global = true, env = "TERMAXAL_SOCKET")]
    socket: Option<PathBuf>,
    /// Never auto-start the daemon.
    #[arg(long, global = true, env = "TERMAXAL_NO_AUTOSTART")]
    no_autostart: bool,
    #[command(subcommand)]
    cmd: Option<Cmd>,
}

#[derive(Subcommand)]
enum Cmd {
    /// Launch the interactive terminal dashboard (default when run with no subcommand).
    Tui,
    /// Connect to an interactive remote shell or manage persistent tmux-lite sessions.
    #[command(subcommand)]
    Shell(ShellCmd),
    /// Manage the background daemon.
    #[command(subcommand)]
    Daemon(DaemonCmd),
    /// Manage port forwards and SOCKS5 proxies.
    #[command(subcommand)]
    Tunnel(TunnelCmd),
    /// Browse, upload, and download files over SFTP.
    #[command(subcommand)]
    Sftp(SftpCmd),
    /// Manage the encrypted configuration vault (hosts, presets, credentials).
    #[command(subcommand)]
    Vault(VaultCmd),
    /// Create or resume session handoffs between mobile and desktop devices.
    #[command(subcommand)]
    Handoff(HandoffCmd),
    /// Run a command with tunnels open; they close when it exits.
    ///
    /// Assigned ports are exported as TERMAXAL_FORWARDED_PORT (first tunnel)
    /// and TERMAXAL_FORWARDED_PORT_<n> / TERMAXAL_FORWARDED_ADDR_<n> (all,
    /// zero-based).
    Exec(ExecArgs),
    /// Probe network interfaces for VPNs/bridges (Tailscale, NetBird, etc.) and discover open SSH servers.
    Probe(ProbeArgs),
    /// Manage cryptographic SSH key pairs (generate securely, list, export for distribution).
    #[command(subcommand)]
    Key(KeyCmd),
    /// Import connections and keys from desktops (OpenSSH, PuTTY, MobaXterm, Termius) or mobile (JuiceSSH, Prompt, ConnectBot).
    Import(ImportArgs),
    /// Check for and apply self-updates across your Tailnet or private release server.
    Update(update::UpdateArgs),
    /// Host an instant private release server for machines across your Tailnet or LAN.
    Serve(update::ServeArgs),
    /// Release-host tooling: signing key and signed update manifests.
    #[command(subcommand, hide = true)]
    Release(update::release::ReleaseCmd),
    /// Daemon status (alias for `daemon status`).
    Status,
}

#[derive(Subcommand)]
enum DaemonCmd {
    /// Run in the foreground (logs to stderr).
    Run,
    /// Start detached if not running.
    Start,
    /// Stop the daemon and every tunnel it owns.
    Stop,
    /// Show sessions and tunnel count.
    Status,
    /// Relay stdin/stdout to the daemon connection (auto-starting it). Used by
    /// the GUI on Windows, where Dart cannot open named pipes directly. Prints
    /// one `TERMAXAL-BRIDGE-READY` line once connected, then relays raw bytes.
    #[command(hide = true)]
    Bridge,
}

#[derive(Args, Clone)]
pub(crate) struct HostKeyArgs {
    /// Deprecated and ignored: unknown host keys are never trusted silently.
    /// You are always asked to confirm (interactive terminal required).
    #[arg(long, hide = true)]
    pub(crate) accept_new: bool,
    /// Extra private key to try first.
    #[arg(short = 'i', long)]
    pub(crate) identity: Option<PathBuf>,
}

#[derive(Subcommand)]
enum TunnelCmd {
    /// Forward a local port to REMOTE via HOST (ssh -L).
    Up {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        /// PORT or HOST:PORT as seen from the SSH server.
        remote: String,
        /// Preferred local port (default: same as remote port, else any free).
        #[arg(short = 'p', long)]
        local_port: Option<u16>,
        /// Fail instead of picking another port if the local port is busy.
        #[arg(long)]
        strict_port: bool,
        #[arg(long, default_value = "127.0.0.1")]
        bind: String,
        /// Keep the tunnel only while this command runs (Ctrl-C to close).
        #[arg(long)]
        hold: bool,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
    /// Start a local SOCKS5 dynamic proxy routed through HOST (ssh -D).
    Socks {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        /// Preferred local SOCKS5 port (default: 1080, else any free).
        #[arg(short = 'p', long, default_value_t = 1080)]
        local_port: u16,
        /// Fail instead of picking another port if the local port is busy.
        #[arg(long)]
        strict_port: bool,
        #[arg(long, default_value = "127.0.0.1")]
        bind: String,
        /// Keep the proxy only while this command runs (Ctrl-C to close).
        #[arg(long)]
        hold: bool,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
    /// Expose a local port on the remote SSH server (ssh -R).
    Remote {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        /// PORT or BIND_ADDR:PORT on the remote server.
        remote: String,
        /// Local target PORT or HOST:PORT to connect to.
        local: String,
        /// Keep the forward only while this command runs (Ctrl-C to close).
        #[arg(long)]
        hold: bool,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
    /// List tunnels.
    #[command(alias = "ls")]
    List,
    /// Force-close a tunnel by id.
    Down { id: u64 },
    /// Release one lease; the tunnel closes when its last lease goes.
    Release { lease_id: u64 },
}

#[derive(Subcommand)]
pub(crate) enum SftpCmd {
    /// List files in a remote directory.
    #[command(alias = "list")]
    Ls {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        /// Remote directory path (default: .).
        #[arg(default_value = ".")]
        path: String,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
    /// Print remote file contents to stdout.
    Cat {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        /// Remote file path.
        path: String,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
    /// Download a remote file to a local destination.
    Get {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        /// Remote file path.
        remote: String,
        /// Local destination file path (defaults to remote file name).
        local: Option<PathBuf>,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
    /// Upload a local file to a remote destination.
    Put {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        /// Local file path.
        local: PathBuf,
        /// Remote destination file path (defaults to local file name).
        remote: Option<String>,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
    /// Remove a remote file or directory.
    Rm {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        /// Remote path.
        path: String,
        /// Remove a directory with everything in it (symlinks inside are removed,
        /// not followed).
        #[arg(short = 'r', long = "recursive")]
        is_dir: bool,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
    /// Create a remote directory.
    Mkdir {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        /// Remote directory path.
        path: String,
        /// Create missing parents; no error if it exists.
        #[arg(short = 'p', long)]
        parents: bool,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
    /// Rename or move a remote file or directory.
    Mv {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        from: String,
        to: String,
        /// Replace an existing file at the destination.
        #[arg(short = 'f', long)]
        force: bool,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
    /// Copy a remote file or directory on the host (keeps modes and times).
    Cp {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        from: String,
        to: String,
        /// Replace existing files at the destination.
        #[arg(short = 'f', long)]
        force: bool,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
    /// Change a remote file's permission bits (octal, e.g. 644).
    Chmod {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        mode: String,
        path: String,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
    /// Show a remote path's type, size, mode, time and link target.
    Stat {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        path: String,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
}

#[derive(Subcommand)]
pub(crate) enum ShellCmd {
    /// Connect to a remote shell (e.g. `termaxal shell <host>` or `termaxal shell connect <host>`).
    Connect {
        /// ssh_config alias or [user@]host[:port].
        host: String,
        /// Force a new session instead of reattaching to an existing active one.
        #[arg(short = 'n', long)]
        new: bool,
        /// Optional command to execute.
        #[arg(short = 'c', long)]
        command: Option<String>,
        #[command(flatten)]
        hk: HostKeyArgs,
    },
    /// Attach to an existing session by ID.
    Attach {
        /// Session ID to attach to.
        id: u64,
    },
    /// List all persistent shell sessions.
    #[command(alias = "ls")]
    List,
    /// Terminate a persistent shell session.
    Kill {
        /// Session ID to kill.
        id: u64,
    },
}

#[derive(Subcommand)]
pub(crate) enum HandoffCmd {
    /// Generate a handoff URI/token for a host session.
    Create {
        /// Target host or alias (or "local").
        host: String,
        /// Optional command to execute.
        #[arg(short = 'c', long)]
        command: Option<String>,
        /// Optional working directory.
        #[arg(long)]
        cwd: Option<String>,
        /// Optional active shell ID to attach to.
        #[arg(long)]
        shell: Option<u64>,
    },
    /// Inspect or resume a handoff session from URI or token.
    Resume {
        /// Handoff token or full termaxal:// URI.
        token: String,
    },
}

#[derive(Subcommand)]
pub(crate) enum VaultCmd {
    /// Show vault status (initialization, locked/unlocked state, entry counts).
    Status,
    /// Initialize a new encrypted configuration vault.
    Init {
        #[arg(long)]
        passphrase: Option<String>,
    },
    /// Unlock the vault in the daemon.
    Unlock {
        #[arg(long)]
        passphrase: Option<String>,
    },
    /// Lock the vault (evicts decrypted data from memory).
    Lock,
    /// List saved hosts, presets, and credentials in the unlocked vault.
    #[command(alias = "ls")]
    List,
    /// Add or update a host entry in the vault.
    AddHost {
        alias: String,
        hostname: String,
        #[arg(short = 'p', long, default_value_t = 22)]
        port: u16,
        #[arg(short = 'u', long)]
        user: Option<String>,
        #[arg(short = 'i', long)]
        identity: Option<PathBuf>,
        #[arg(short = 't', long = "tag")]
        tags: Vec<String>,
    },
    /// Remove a host entry from the vault.
    RmHost { alias: String },
    /// Add or update a port forwarding preset in the vault.
    AddPreset {
        name: String,
        #[arg(long)]
        host: String,
        /// Local port forwards (e.g. -L 8080:localhost:80 or -L 5432)
        #[arg(short = 'L', long = "forward")]
        forwards: Vec<String>,
        /// Dynamic SOCKS5 proxy port(s) (e.g. -D 1080)
        #[arg(short = 'D', long = "socks")]
        socks: Vec<u16>,
        /// Remote port forwards (e.g. -R 2222:localhost:22)
        #[arg(short = 'R', long = "remote")]
        remotes: Vec<String>,
    },
    /// Remove a preset from the vault.
    RmPreset { name: String },
    /// Apply a preset: spins up all its configured tunnels via the daemon.
    Apply {
        name: String,
        /// Keep tunnels only while this command runs (hold until Ctrl-C).
        #[arg(long)]
        hold: bool,
    },
    /// Store a sensitive credential secret in the vault.
    SetSecret {
        key: String,
        #[arg(long)]
        value: Option<String>,
    },
    /// Retrieve a credential secret from the vault.
    GetSecret { key: String },
    /// Remove a credential secret from the vault.
    RmSecret { key: String },
    /// Change the master passphrase of the vault.
    Passwd,
    /// Manage decentralized synchronization of the encrypted vault.
    #[command(subcommand)]
    Sync(VaultSyncCmd),
}

#[derive(Subcommand)]
pub(crate) enum VaultSyncCmd {
    /// Show current sync configuration and status.
    Status,
    /// Configure remote synchronization backend.
    Config {
        /// Git remote repository URL (e.g. git@github.com:user/vault.git).
        #[arg(long)]
        git: Option<String>,
        /// Git branch name (defaults to main).
        #[arg(long, default_value = "main")]
        branch: String,
        /// Direct file destination (e.g. Nextcloud / Syncthing local folder).
        #[arg(long)]
        file: Option<PathBuf>,
    },
    /// Push local encrypted vault to configured remote backend.
    Push,
    /// Pull remote encrypted vault from configured backend.
    Pull,
}

#[derive(Args)]
pub(crate) struct ProbeArgs {
    /// Port to scan for open SSH server (default 22).
    #[arg(short, long, default_value_t = 22)]
    port: u16,
    /// Timeout per probed host in milliseconds.
    #[arg(long, default_value_t = 400)]
    timeout: u64,
    /// Only list detected interfaces and VPN classifications without scanning.
    #[arg(long)]
    interfaces: bool,
    /// Optional target IP/subnet overrides (comma-separated or repeatable).
    #[arg(short = 't', long)]
    target: Vec<String>,
    /// Disable local subnet sweep and only test detected VPN/peer addresses.
    #[arg(long)]
    no_subnet: bool,
}

#[derive(Subcommand)]
pub(crate) enum KeyCmd {
    /// List detected cryptographic SSH keys in ~/.ssh/.
    #[command(alias = "ls")]
    List,
    /// Generate a new secure cryptographic SSH key pair (Ed25519, RSA, or ECDSA).
    #[command(alias = "generate")]
    Gen {
        /// Algorithm: ed25519 (recommended), rsa, or ecdsa.
        #[arg(short = 't', long, default_value = "ed25519")]
        algo: String,
        /// Key name / filename (default: id_<algo>).
        #[arg(short = 'n', long)]
        name: Option<String>,
        /// Comment string (e.g. user@hostname).
        #[arg(short = 'C', long)]
        comment: Option<String>,
        /// Optional passphrase to encrypt key.
        #[arg(short, long)]
        passphrase: Option<String>,
    },
    /// Export an SSH public key for distribution (prints authorized_keys line & helpers).
    Export {
        /// Key name (e.g. id_ed25519) or path.
        name_or_path: String,
        /// Only print the raw authorized_keys line.
        #[arg(long)]
        authorized_keys: bool,
        /// Print the ssh-copy-id command.
        #[arg(long)]
        copy_id: bool,
    },
    /// Install your SSH public key on a remote host via a one-time password check (ssh-copy-id).
    #[command(alias = "copy-id", alias = "install")]
    Setup {
        /// Target host: alias from ~/.ssh/config or [user@]host[:port].
        host: String,
        /// Existing key name (e.g. id_ed25519) or path. Auto-selects or generates Ed25519 if omitted.
        #[arg(short = 'i', long = "key")]
        key: Option<String>,
        /// Always generate a fresh Ed25519 key pair instead of reusing an existing one.
        #[arg(long)]
        new_key: bool,
        /// Fail instead of generating a new Ed25519 key if no local key exists.
        #[arg(long)]
        no_generate: bool,
        /// Deprecated and ignored: unknown host keys always require confirmation.
        #[arg(long, hide = true)]
        accept_new: bool,
    },
}

#[derive(Args)]
pub(crate) struct ImportArgs {
    /// File to import (e.g. termius.json, juicessh.json, ~/.ssh/config, putty.reg, etc.)
    pub(crate) file: Option<PathBuf>,
    /// Format: auto, openssh, termius, juicessh, prompt, putty, mobaxterm, connectbot, csv, uri
    #[arg(short = 'f', long, default_value = "auto")]
    pub(crate) format: String,
    /// Auto-scan desktop environment (~/.ssh/config, ~/.ssh/ keys, PuTTY sessions)
    #[arg(long)]
    pub(crate) scan_desktop: bool,
    /// Preview discovered hosts and keys without saving
    #[arg(long)]
    pub(crate) dry_run: bool,
    /// Save imported hosts and presets into encrypted vault (default true)
    #[arg(long, default_value_t = true)]
    pub(crate) to_vault: bool,
    /// Append imported hosts to ~/.ssh/config
    #[arg(long)]
    pub(crate) to_ssh_config: bool,
}

#[derive(Args)]
struct ExecArgs {
    /// HOST:PORT or HOST:REMOTE_HOST:PORT. Repeatable.
    #[arg(short = 't', long = "tunnel", required = true)]
    tunnels: Vec<String>,
    #[command(flatten)]
    hk: HostKeyArgs,
    #[arg(last = true, required = true)]
    command: Vec<String>,
}

fn main() -> ExitCode {
    let mut args: Vec<String> = std::env::args().collect();
    if let Some(arg0) = args.first() {
        let p = std::path::Path::new(arg0);
        if p.file_stem().and_then(|s| s.to_str()) == Some("termaxald") {
            return run_daemon_foreground(None);
        }
    }
    if args.len() >= 3 && args[1] == "shell" {
        let sub = &args[2];
        if ![
            "connect",
            "attach",
            "list",
            "ls",
            "kill",
            "--help",
            "-h",
            "-V",
            "--version",
        ]
        .contains(&sub.as_str())
        {
            args.insert(2, "connect".to_string());
        }
    }
    if uses_deprecated_accept_new(&args) {
        eprintln!(
            "termaxal: warning: --accept-new is deprecated and ignored; unknown host keys now require confirmation (or add the key beforehand, e.g. with ssh-keyscan)"
        );
    }
    let cli = Cli::parse_from(args);
    if matches!(cli.cmd, Some(Cmd::Daemon(DaemonCmd::Run))) {
        return run_daemon_foreground(cli.socket);
    }
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("tokio runtime");
    match rt.block_on(run(cli)) {
        Ok(code) => code,
        Err(e) => {
            eprintln!("termaxal: {e:#}");
            ExitCode::FAILURE
        }
    }
}

/// True if `--accept-new` appears before any `--` (after which args belong to
/// the remote command).
fn uses_deprecated_accept_new(args: &[String]) -> bool {
    args.iter()
        .skip(1)
        .take_while(|a| a.as_str() != "--")
        .any(|a| a == "--accept-new")
}

fn run_daemon_foreground(socket: Option<PathBuf>) -> ExitCode {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_env("TERMAXAL_LOG")
                .unwrap_or_else(|_| "info".into()),
        )
        .with_writer(std::io::stderr)
        .init();
    let rt = tokio::runtime::Runtime::new().expect("tokio runtime");
    let opts = daemon::DaemonOptions {
        socket: socket.unwrap_or_else(paths::socket_path),
        engine: termaxal_core::EngineConfig::from_env(),
    };
    match rt.block_on(daemon::run(opts)) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("termaxald: {e}");
            ExitCode::FAILURE
        }
    }
}

/// Unix-domain socket on Unix, named pipe on Windows.
pub(crate) type Conn = Client<termaxal_core::ipc::LocalStream>;

pub(crate) struct Ctx {
    json: bool,
    socket: PathBuf,
    autostart: bool,
}

impl Ctx {
    pub(crate) async fn connect(&self) -> Result<Conn> {
        match Client::connect(&self.socket).await {
            Ok(c) => Ok(c),
            Err(_) if self.autostart => {
                spawn_daemon(&self.socket)?;
                wait_for_daemon(&self.socket).await
            }
            Err(e) => Err(anyhow!(
                "daemon not reachable at {} ({e}); run `termaxal daemon start`",
                self.socket.display()
            )),
        }
    }

    fn print<T: serde::Serialize>(&self, v: &T, human: impl FnOnce()) {
        if self.json {
            println!("{}", serde_json::to_string_pretty(v).unwrap());
        } else {
            human();
        }
    }
}

async fn run(cli: Cli) -> Result<ExitCode> {
    let ctx = Ctx {
        json: cli.json,
        socket: cli.socket.unwrap_or_else(paths::socket_path),
        autostart: !cli.no_autostart,
    };
    match cli.cmd.unwrap_or(Cmd::Tui) {
        Cmd::Tui => {
            tui::run(&ctx).await?;
        }
        Cmd::Daemon(DaemonCmd::Run) => unreachable!(),
        Cmd::Daemon(DaemonCmd::Start) => {
            if Client::connect(&ctx.socket).await.is_ok() {
                ctx.print(&json!({"running": true, "started": false}), || {
                    println!("termaxald already running")
                });
            } else {
                spawn_daemon(&ctx.socket)?;
                wait_for_daemon(&ctx.socket).await?;
                ctx.print(&json!({"running": true, "started": true}), || {
                    println!("termaxald started ({})", ctx.socket.display())
                });
            }
        }
        Cmd::Daemon(DaemonCmd::Stop) => match Client::connect(&ctx.socket).await {
            Ok(mut c) => {
                let _: Value = c.call(method::DAEMON_SHUTDOWN, json!({})).await?;
                for _ in 0..100 {
                    if daemon_gone(&ctx.socket).await {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
                ctx.print(&json!({"stopped": true}), || println!("termaxald stopped"));
            }
            Err(_) => ctx.print(&json!({"stopped": false}), || {
                println!("termaxald not running")
            }),
        },
        Cmd::Daemon(DaemonCmd::Bridge) => return ipc_bridge(&ctx).await,
        Cmd::Daemon(DaemonCmd::Status) | Cmd::Status => {
            let mut c = match Client::connect(&ctx.socket).await {
                Ok(c) => c,
                Err(_) => {
                    ctx.print(&json!({"running": false}), || {
                        println!("termaxald not running")
                    });
                    return Ok(ExitCode::from(3));
                }
            };
            let s: DaemonStatus = c.call(method::DAEMON_STATUS, json!({})).await?;
            ctx.print(&s, || print_status(&s));
        }
        Cmd::Tunnel(t) => return tunnel_cmd(&ctx, t).await,
        Cmd::Sftp(s) => return sftp_cmd(&ctx, s).await,
        Cmd::Shell(s) => return shell_cmd(&ctx, s).await,
        Cmd::Vault(v) => return vault_cmd(&ctx, v).await,
        Cmd::Handoff(h) => return handoff_cmd(&ctx, h).await,
        Cmd::Probe(p) => return probe_cmd(&ctx, p).await,
        Cmd::Key(k) => return key_cmd(&ctx, k).await,
        Cmd::Import(a) => return import_cmd(&ctx, a).await,
        Cmd::Update(a) => {
            update::run_update(a).await?;
        }
        Cmd::Serve(a) => {
            update::run_serve(a).await?;
        }
        Cmd::Release(r) => update::release::run(r)?,
        Cmd::Exec(a) => return exec_cmd(&ctx, a).await,
    }
    Ok(ExitCode::SUCCESS)
}

async fn tunnel_cmd(ctx: &Ctx, cmd: TunnelCmd) -> Result<ExitCode> {
    match cmd {
        TunnelCmd::Up {
            host,
            remote,
            local_port,
            strict_port,
            bind,
            hold,
            hk,
        } => {
            let (remote_host, remote_port) = parse_remote(&remote)?;
            let mut c = ctx.connect().await?;
            let params = TunnelUpParams {
                kind: TunnelKind::Local,
                host,
                remote_host,
                remote_port,
                // Mirror the remote port locally when possible: `-L 5432:...:5432`.
                local_port: Some(local_port.unwrap_or(remote_port)),
                bind,
                strict_port,
                persist: !hold,
                identity: hk.identity.as_ref().map(|p| abs(p)),
                trust_host_key: None,
                key_passphrase: None,
            };
            let r = tunnel_up(&mut c, params, &hk).await?;
            ctx.print(&r, || print_up(&r));
            if hold {
                hold_until_ctrl_c(&mut c, r.lease_id, ctx.json).await?;
            }
        }
        TunnelCmd::Socks {
            host,
            local_port,
            strict_port,
            bind,
            hold,
            hk,
        } => {
            let mut c = ctx.connect().await?;
            let params = TunnelUpParams {
                kind: TunnelKind::Dynamic,
                host,
                remote_host: "socks5".into(),
                remote_port: 0,
                local_port: Some(local_port),
                bind,
                strict_port,
                persist: !hold,
                identity: hk.identity.as_ref().map(|p| abs(p)),
                trust_host_key: None,
                key_passphrase: None,
            };
            let r = tunnel_up(&mut c, params, &hk).await?;
            ctx.print(&r, || print_up(&r));
            if hold {
                hold_until_ctrl_c(&mut c, r.lease_id, ctx.json).await?;
            }
        }
        TunnelCmd::Remote {
            host,
            remote,
            local,
            hold,
            hk,
        } => {
            let (remote_host, remote_port) = parse_remote(&remote)?;
            let (bind, local_port) = parse_remote(&local)?;
            let mut c = ctx.connect().await?;
            let params = TunnelUpParams {
                kind: TunnelKind::Remote,
                host,
                remote_host,
                remote_port,
                local_port: Some(local_port),
                bind,
                strict_port: false,
                persist: !hold,
                identity: hk.identity.as_ref().map(|p| abs(p)),
                trust_host_key: None,
                key_passphrase: None,
            };
            let r = tunnel_up(&mut c, params, &hk).await?;
            ctx.print(&r, || print_up(&r));
            if hold {
                hold_until_ctrl_c(&mut c, r.lease_id, ctx.json).await?;
            }
        }
        TunnelCmd::List => {
            let mut c = ctx.connect().await?;
            let l: TunnelList = c.call(method::TUNNEL_LIST, json!({})).await?;
            ctx.print(&l, || print_tunnels(&l.tunnels));
        }
        TunnelCmd::Down { id } => {
            let mut c = ctx.connect().await?;
            let t: TunnelInfo = c.call(method::TUNNEL_DOWN, json!({"id": id})).await?;
            ctx.print(&t, || {
                println!("closed tunnel {} (local port {})", t.id, t.local_port)
            });
        }
        TunnelCmd::Release { lease_id } => {
            let mut c = ctx.connect().await?;
            let r: ReleaseResult = c
                .call(method::TUNNEL_RELEASE, json!({"lease_id": lease_id}))
                .await?;
            ctx.print(&r, || {
                if r.tunnel_closed {
                    println!("released lease {lease_id}; tunnel {} closed", r.tunnel_id)
                } else {
                    println!(
                        "released lease {lease_id}; tunnel {} still in use",
                        r.tunnel_id
                    )
                }
            });
        }
    }
    Ok(ExitCode::SUCCESS)
}

async fn hold_until_ctrl_c(c: &mut Conn, lease_id: u64, json_mode: bool) -> Result<()> {
    if !json_mode {
        eprintln!("holding tunnel open; Ctrl-C to close");
    }
    tokio::signal::ctrl_c().await?;
    let _: ReleaseResult = c
        .call(method::TUNNEL_RELEASE, json!({"lease_id": lease_id}))
        .await?;
    Ok(())
}

async fn exec_cmd(ctx: &Ctx, a: ExecArgs) -> Result<ExitCode> {
    let specs = a
        .tunnels
        .iter()
        .map(|s| parse_exec_tunnel(s))
        .collect::<Result<Vec<_>>>()?;
    // One connection holds every lease; if we die, the daemon reclaims them.
    let mut c = ctx.connect().await?;
    let mut cmd = std::process::Command::new(&a.command[0]);
    cmd.args(&a.command[1..]);
    for (i, (host, rhost, rport)) in specs.into_iter().enumerate() {
        let r = tunnel_up(
            &mut c,
            TunnelUpParams {
                kind: TunnelKind::Local,
                host,
                remote_host: rhost,
                remote_port: rport,
                local_port: None,
                bind: "127.0.0.1".into(),
                strict_port: false,
                persist: false,
                identity: a.hk.identity.as_ref().map(|p| abs(p)),
                trust_host_key: None,
                key_passphrase: None,
            },
            &a.hk,
        )
        .await?;
        let port = r.tunnel.local_port.to_string();
        let addr = format!("{}:{}", r.tunnel.bind, port);
        if i == 0 {
            cmd.env("TERMAXAL_FORWARDED_PORT", &port);
            cmd.env("TERMAXAL_FORWARDED_ADDR", &addr);
        }
        cmd.env(format!("TERMAXAL_FORWARDED_PORT_{i}"), &port);
        cmd.env(format!("TERMAXAL_FORWARDED_ADDR_{i}"), &addr);
    }
    let status = tokio::task::spawn_blocking(move || cmd.status())
        .await?
        .with_context(|| format!("failed to run {}", a.command[0]))?;
    drop(c); // releases every connection-scoped lease
    Ok(exit_code(status))
}

async fn sftp_cmd(ctx: &Ctx, cmd: SftpCmd) -> Result<ExitCode> {
    let mut c = ctx.connect().await?;
    match cmd {
        SftpCmd::Ls { host, path, hk } => {
            let mut trust = None;
            let res: SftpListResult = loop {
                let params = SftpListParams {
                    host: host.clone(),
                    path: path.clone(),
                    identity: hk.identity.as_ref().map(|p| abs(p)),
                    trust_host_key: trust.clone(),
                    key_passphrase: None,
                };
                match c.call::<SftpListResult>(method::SFTP_LIST, &params).await {
                    Ok(r) => break r,
                    Err(ClientError::Rpc(e)) if e.code == code::HOST_KEY_UNKNOWN => {
                        let d = e.data.unwrap_or_default();
                        let fp = d["fingerprint"].as_str().unwrap_or_default().to_string();
                        if fp.is_empty() || trust.as_deref() == Some(&fp) {
                            bail!("{}", e.message);
                        }
                        if !confirm_host_key(&d)? {
                            bail!(
                                "host key rejected; connection aborted and nothing was saved to known_hosts"
                            );
                        }
                        trust = Some(fp);
                    }
                    Err(e) => return Err(e.into()),
                }
            };
            ctx.print(&res, || print_sftp_list(&res));
        }
        SftpCmd::Cat { host, path, hk } => {
            let mut offset = 0u64;
            let chunk_size = 64 * 1024;
            let mut trust = None;
            let mut stdout = std::io::stdout();
            loop {
                let params = SftpReadParams {
                    host: host.clone(),
                    path: path.clone(),
                    offset,
                    length: chunk_size,
                    identity: hk.identity.as_ref().map(|p| abs(p)),
                    trust_host_key: trust.clone(),
                    key_passphrase: None,
                };
                let res: SftpReadResult = match c.call(method::SFTP_READ, &params).await {
                    Ok(r) => r,
                    Err(ClientError::Rpc(e)) if e.code == code::HOST_KEY_UNKNOWN => {
                        let d = e.data.unwrap_or_default();
                        let fp = d["fingerprint"].as_str().unwrap_or_default().to_string();
                        if fp.is_empty() || trust.as_deref() == Some(&fp) {
                            bail!("{}", e.message);
                        }
                        if !confirm_host_key(&d)? {
                            bail!(
                                "host key rejected; connection aborted and nothing was saved to known_hosts"
                            );
                        }
                        trust = Some(fp);
                        continue;
                    }
                    Err(e) => return Err(e.into()),
                };
                let data = Base64::decode_vec(&res.data_base64)
                    .map_err(|e| anyhow!("corrupt base64 data: {e}"))?;
                stdout.write_all(&data)?;
                offset += res.bytes_read as u64;
                if res.eof || res.bytes_read == 0 {
                    break;
                }
            }
            stdout.flush()?;
        }
        SftpCmd::Get {
            host,
            remote,
            local,
            hk,
        } => {
            let local_path = match local {
                Some(p) => p,
                None => {
                    let filename = remote
                        .rsplit(['/', '\\'])
                        .next()
                        .unwrap_or("downloaded_file");
                    PathBuf::from(if filename.is_empty() {
                        "downloaded_file"
                    } else {
                        filename
                    })
                }
            };
            let mut file = std::fs::File::create(&local_path)
                .with_context(|| format!("failed to create local file {}", local_path.display()))?;
            let mut offset = 0u64;
            let chunk_size = 64 * 1024;
            let mut trust = None;
            loop {
                let params = SftpReadParams {
                    host: host.clone(),
                    path: remote.clone(),
                    offset,
                    length: chunk_size,
                    identity: hk.identity.as_ref().map(|p| abs(p)),
                    trust_host_key: trust.clone(),
                    key_passphrase: None,
                };
                let res: SftpReadResult = match c.call(method::SFTP_READ, &params).await {
                    Ok(r) => r,
                    Err(ClientError::Rpc(e)) if e.code == code::HOST_KEY_UNKNOWN => {
                        let d = e.data.unwrap_or_default();
                        let fp = d["fingerprint"].as_str().unwrap_or_default().to_string();
                        if fp.is_empty() || trust.as_deref() == Some(&fp) {
                            bail!("{}", e.message);
                        }
                        if !confirm_host_key(&d)? {
                            bail!(
                                "host key rejected; connection aborted and nothing was saved to known_hosts"
                            );
                        }
                        trust = Some(fp);
                        continue;
                    }
                    Err(e) => return Err(e.into()),
                };
                let data = Base64::decode_vec(&res.data_base64)
                    .map_err(|e| anyhow!("corrupt base64 data: {e}"))?;
                file.write_all(&data)?;
                offset += res.bytes_read as u64;
                if res.eof || res.bytes_read == 0 {
                    break;
                }
            }
            file.flush()?;
            ctx.print(
                &json!({"remote": remote, "local": local_path.display().to_string(), "bytes": offset}),
                || {
                    println!(
                        "Downloaded {} -> {} ({})",
                        remote,
                        local_path.display(),
                        human_bytes(offset)
                    );
                },
            );
        }
        SftpCmd::Put {
            host,
            local,
            remote,
            hk,
        } => {
            let mut file = std::fs::File::open(&local)
                .with_context(|| format!("failed to open local file {}", local.display()))?;
            let remote_path = match remote {
                Some(r) => r,
                None => local
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or("uploaded_file")
                    .to_string(),
            };
            let mut offset = 0u64;
            let chunk_size = 64 * 1024;
            let mut trust = None;
            let mut buf = vec![0u8; chunk_size];
            loop {
                use std::io::Read;
                let n = file.read(&mut buf)?;
                if n == 0 {
                    if offset == 0 {
                        // Empty file case
                        let params = SftpWriteParams {
                            host: host.clone(),
                            path: remote_path.clone(),
                            data_base64: String::new(),
                            offset: 0,
                            truncate: true,
                            identity: hk.identity.as_ref().map(|p| abs(p)),
                            trust_host_key: trust.clone(),
                            key_passphrase: None,
                        };
                        let _: SftpWriteResult = c.call(method::SFTP_WRITE, &params).await?;
                    }
                    break;
                }
                let b64 = Base64::encode_string(&buf[..n]);
                let params = SftpWriteParams {
                    host: host.clone(),
                    path: remote_path.clone(),
                    data_base64: b64,
                    offset,
                    truncate: offset == 0,
                    identity: hk.identity.as_ref().map(|p| abs(p)),
                    trust_host_key: trust.clone(),
                    key_passphrase: None,
                };
                let res: SftpWriteResult = match c.call(method::SFTP_WRITE, &params).await {
                    Ok(r) => r,
                    Err(ClientError::Rpc(e)) if e.code == code::HOST_KEY_UNKNOWN => {
                        let d = e.data.unwrap_or_default();
                        let fp = d["fingerprint"].as_str().unwrap_or_default().to_string();
                        if fp.is_empty() || trust.as_deref() == Some(&fp) {
                            bail!("{}", e.message);
                        }
                        if !confirm_host_key(&d)? {
                            bail!(
                                "host key rejected; connection aborted and nothing was saved to known_hosts"
                            );
                        }
                        trust = Some(fp);
                        use std::io::Seek;
                        file = std::fs::File::open(&local)?;
                        file.seek(std::io::SeekFrom::Start(offset))?;
                        continue;
                    }
                    Err(e) => return Err(e.into()),
                };
                offset += res.bytes_written as u64;
                if n < chunk_size {
                    break;
                }
            }
            ctx.print(
                &json!({"local": local.display().to_string(), "remote": remote_path, "bytes": offset}),
                || {
                    println!(
                        "Uploaded {} -> {} ({})",
                        local.display(),
                        remote_path,
                        human_bytes(offset)
                    );
                },
            );
        }
        SftpCmd::Mv {
            host,
            from,
            to,
            force,
            hk,
        } => {
            let p = |trust| SftpRenameParams {
                target: sftp_target(&host, &hk, trust),
                from: from.clone(),
                to: to.clone(),
                overwrite: force,
            };
            let _: Value = call_trusting(&mut c, method::SFTP_RENAME, p, &hk).await?;
            ctx.print(&json!({"from": from, "to": to}), || {
                println!("Moved {from} -> {to}")
            });
        }
        SftpCmd::Cp {
            host,
            from,
            to,
            force,
            hk,
        } => {
            let p = |trust| SftpCopyParams {
                target: sftp_target(&host, &hk, trust),
                from: from.clone(),
                to: to.clone(),
                overwrite: force,
            };
            let r: SftpCopyResult = call_trusting(&mut c, method::SFTP_COPY, p, &hk).await?;
            ctx.print(
                &json!({"from": from, "to": to, "files": r.files, "bytes": r.bytes, "links_skipped": r.links_skipped}),
                || {
                    println!("Copied {from} -> {to} ({} files, {})", r.files, human_bytes(r.bytes));
                    if r.links_skipped > 0 {
                        println!("  {} symlinks not copied", r.links_skipped);
                    }
                },
            );
        }
        SftpCmd::Chmod {
            host,
            mode,
            path,
            hk,
        } => {
            let bits = u32::from_str_radix(mode.trim_start_matches("0o"), 8)
                .ok()
                .filter(|m| *m <= 0o7777)
                .ok_or_else(|| anyhow!("mode must be octal, like 644 or 0755"))?;
            let p = |trust| SftpSetstatParams {
                target: sftp_target(&host, &hk, trust),
                path: path.clone(),
                permissions: Some(bits),
                mtime: None,
            };
            let _: Value = call_trusting(&mut c, method::SFTP_SETSTAT, p, &hk).await?;
            ctx.print(&json!({"path": path, "mode": format!("{bits:o}")}), || {
                println!("{path}: mode {bits:o}")
            });
        }
        SftpCmd::Stat { host, path, hk } => {
            let p = |trust| SftpStatParams {
                target: sftp_target(&host, &hk, trust),
                path: path.clone(),
                follow: false,
            };
            let r: SftpStatResult = call_trusting(&mut c, method::SFTP_STAT, p, &hk).await?;
            ctx.print(&serde_json::to_value(&r)?, || match &r.entry {
                None => println!("{path}: does not exist"),
                Some(e) => {
                    let kind = if e.is_symlink {
                        "symlink"
                    } else if e.is_dir {
                        "directory"
                    } else {
                        "file"
                    };
                    println!("{path}: {kind}, {} ({} bytes)", human_bytes(e.size), e.size);
                    if let Some(m) = e.permissions {
                        println!("  mode     {:o}", m & 0o7777);
                    }
                    println!("  modified {}", e.modified);
                    if let Some(t) = &r.link_target {
                        println!("  -> {t}");
                    }
                }
            });
            if r.entry.is_none() {
                return Ok(ExitCode::FAILURE);
            }
        }
        SftpCmd::Mkdir {
            host,
            path,
            parents,
            hk,
        } => {
            let mut trust = None;
            loop {
                let params = SftpMkdirParams {
                    host: host.clone(),
                    path: path.clone(),
                    identity: hk.identity.as_ref().map(|p| abs(p)),
                    trust_host_key: trust.clone(),
                    key_passphrase: None,
                    parents,
                };
                match c.call::<Value>(method::SFTP_MKDIR, &params).await {
                    Ok(_) => break,
                    Err(ClientError::Rpc(e)) if e.code == code::HOST_KEY_UNKNOWN => {
                        let d = e.data.unwrap_or_default();
                        let fp = d["fingerprint"].as_str().unwrap_or_default().to_string();
                        if fp.is_empty() || trust.as_deref() == Some(&fp) {
                            bail!("{}", e.message);
                        }
                        if !confirm_host_key(&d)? {
                            bail!(
                                "host key rejected; connection aborted and nothing was saved to known_hosts"
                            );
                        }
                        trust = Some(fp);
                    }
                    Err(e) => return Err(e.into()),
                }
            }
            ctx.print(&json!({"created": true, "path": path}), || {
                println!("Created remote directory {path}");
            });
        }
        SftpCmd::Rm {
            host,
            path,
            is_dir,
            hk,
        } => {
            let mut trust = None;
            loop {
                let params = SftpRemoveParams {
                    host: host.clone(),
                    path: path.clone(),
                    is_dir,
                    identity: hk.identity.as_ref().map(|p| abs(p)),
                    trust_host_key: trust.clone(),
                    key_passphrase: None,
                    recursive: is_dir,
                };
                match c.call::<Value>(method::SFTP_REMOVE, &params).await {
                    Ok(_) => break,
                    Err(ClientError::Rpc(e)) if e.code == code::HOST_KEY_UNKNOWN => {
                        let d = e.data.unwrap_or_default();
                        let fp = d["fingerprint"].as_str().unwrap_or_default().to_string();
                        if fp.is_empty() || trust.as_deref() == Some(&fp) {
                            bail!("{}", e.message);
                        }
                        if !confirm_host_key(&d)? {
                            bail!(
                                "host key rejected; connection aborted and nothing was saved to known_hosts"
                            );
                        }
                        trust = Some(fp);
                    }
                    Err(e) => return Err(e.into()),
                }
            }
            ctx.print(&json!({"removed": true, "path": path}), || {
                println!("Removed remote {path}");
            });
        }
    }
    Ok(ExitCode::SUCCESS)
}

fn sftp_target(host: &str, hk: &HostKeyArgs, trust: Option<String>) -> SftpTarget {
    SftpTarget {
        host: host.to_string(),
        identity: hk.identity.as_ref().map(|p| abs(p)),
        trust_host_key: trust,
        key_passphrase: None,
    }
}

/// Calls an SFTP method, asking to trust an unknown host key and retrying
/// once trusted.
async fn call_trusting<P: serde::Serialize, R: serde::de::DeserializeOwned>(
    c: &mut Conn,
    method: &str,
    params: impl Fn(Option<String>) -> P,
    _hk: &HostKeyArgs,
) -> Result<R> {
    let mut trust: Option<String> = None;
    loop {
        match c.call::<R>(method, &params(trust.clone())).await {
            Ok(r) => return Ok(r),
            Err(ClientError::Rpc(e)) if e.code == code::HOST_KEY_UNKNOWN => {
                let d = e.data.unwrap_or_default();
                let fp = d["fingerprint"].as_str().unwrap_or_default().to_string();
                if fp.is_empty() || trust.as_deref() == Some(&fp) {
                    bail!("{}", e.message);
                }
                if !confirm_host_key(&d)? {
                    bail!(
                        "host key rejected; connection aborted and nothing was saved to known_hosts"
                    );
                }
                trust = Some(fp);
            }
            Err(e) => return Err(e.into()),
        }
    }
}

fn print_sftp_list(r: &SftpListResult) {
    println!("{}:{}", r.host, r.canonical_path);
    if r.entries.is_empty() {
        println!("  (empty directory)");
        return;
    }
    println!("{:<10} {:>10}  {:<12}  NAME", "PERMS", "SIZE", "MODIFIED");
    for e in &r.entries {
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
        let name = if e.is_dir {
            format!("{}/", e.name)
        } else {
            e.name.clone()
        };
        println!(
            "{:<10} {:>10}  {:<12}  {}",
            perms,
            size,
            format_time(e.modified),
            name
        );
    }
}

pub(crate) fn format_time(ts: u64) -> String {
    if ts == 0 {
        return "-".into();
    }
    use std::time::{Duration, UNIX_EPOCH};
    let d = UNIX_EPOCH + Duration::from_secs(ts);
    match d.duration_since(UNIX_EPOCH) {
        Ok(dur) => {
            let secs = dur.as_secs();
            let days = secs / 86400;
            let rem_secs = secs % 86400;
            let hours = rem_secs / 3600;
            let mins = (rem_secs % 3600) / 60;
            format!("+{days}d {hours:02}:{mins:02}")
        }
        Err(_) => "-".into(),
    }
}

async fn shell_cmd(ctx: &Ctx, cmd: ShellCmd) -> Result<ExitCode> {
    match cmd {
        ShellCmd::Connect {
            host,
            new,
            command,
            hk,
        } => {
            let mut c = ctx.connect().await?;
            if !new && command.is_none() {
                // Check if there is an active session for this host
                if let Ok(list) = c.call::<ShellList>(method::SHELL_LIST, json!({})).await
                    && let Some(existing) = list
                        .shells
                        .into_iter()
                        .find(|s| s.alive && (s.host == host || s.host.starts_with(&host)))
                {
                    eprintln!(
                        "Reattaching to active session {} on {}... (pass --new for fresh session)",
                        existing.id, existing.host
                    );
                    return attach_stream(ctx, existing.id).await;
                }
            }

            let (cols, rows) = ratatui::crossterm::terminal::size().unwrap_or((80, 24));
            let term = std::env::var("TERM").unwrap_or_else(|_| "xterm-256color".into());

            let mut trust = None;
            let mut key_override = hk.identity.as_ref().map(|p| abs(p));
            let mut offered_key_setup = false;
            let open_res: ShellOpenResult = loop {
                let params = ShellOpenParams {
                    host: host.clone(),
                    term: term.clone(),
                    cols: cols as u32,
                    rows: rows as u32,
                    command: command.clone(),
                    identity: key_override.clone(),
                    trust_host_key: trust.clone(),
                    key_passphrase: None,
                };
                match c.call::<ShellOpenResult>(method::SHELL_OPEN, &params).await {
                    Ok(r) => break r,
                    Err(ClientError::Rpc(e)) if e.code == code::HOST_KEY_UNKNOWN => {
                        let d = e.data.unwrap_or_default();
                        let fp = d["fingerprint"].as_str().unwrap_or_default().to_string();
                        if fp.is_empty() || trust.as_deref() == Some(&fp) {
                            bail!("{}", e.message);
                        }
                        if !confirm_host_key(&d)? {
                            bail!(
                                "host key rejected; connection aborted and nothing was saved to known_hosts"
                            );
                        }
                        trust = Some(fp);
                    }
                    Err(ClientError::Rpc(e))
                        if e.code == code::AUTH_FAILED
                            && !offered_key_setup
                            && std::io::stdin().is_terminal()
                            && rpc_allows_password(e.data.as_ref()) =>
                    {
                        offered_key_setup = true;
                        if confirm_key_setup(&host)? {
                            let installed = run_key_setup_interactive(
                                ctx,
                                &host,
                                key_override.clone(),
                                false,
                                true,
                            )
                            .await?;
                            key_override = Some(installed.key_path);
                            continue;
                        }
                        return Err(ClientError::Rpc(e).into());
                    }
                    Err(e) => return Err(e.into()),
                }
            };

            attach_stream(ctx, open_res.shell_id).await
        }
        ShellCmd::Attach { id } => attach_stream(ctx, id).await,
        ShellCmd::List => {
            let mut c = ctx.connect().await?;
            let list: ShellList = c.call(method::SHELL_LIST, json!({})).await?;
            ctx.print(&list, || print_shell_list(&list.shells));
            Ok(ExitCode::SUCCESS)
        }
        ShellCmd::Kill { id } => {
            let mut c = ctx.connect().await?;
            let _: Value = c.call(method::SHELL_KILL, json!({"shell_id": id})).await?;
            ctx.print(&json!({"killed": true, "shell_id": id}), || {
                println!("Killed session {id}");
            });
            Ok(ExitCode::SUCCESS)
        }
    }
}

async fn attach_stream(ctx: &Ctx, shell_id: u64) -> Result<ExitCode> {
    let mut c = ctx.connect().await?;
    let is_tty = std::io::stdin().is_terminal();
    // A local terminal owns the size of the shell it attaches to: apply it before the
    // replay so history is redrawn for this grid. GUI viewers follow it and scale.
    if is_tty && let Ok((cols, rows)) = ratatui::crossterm::terminal::size() {
        let _ = c
            .call::<Value>(
                method::SHELL_RESIZE,
                json!({"shell_id": shell_id, "cols": cols, "rows": rows}),
            )
            .await;
    }
    let req_params = ShellStreamParams {
        shell_id,
        replay: true,
        size_events: false,
    };
    let _res: ShellStreamResult = c.call(method::SHELL_STREAM, &req_params).await?;

    if is_tty {
        let _ = ratatui::crossterm::terminal::enable_raw_mode();
        eprint!("\r[connected to session {shell_id} — detach with Ctrl-] or Ctrl-A d]\r\n");
    }

    struct RawGuard(bool);
    impl Drop for RawGuard {
        fn drop(&mut self) {
            if self.0 {
                let _ = ratatui::crossterm::terminal::disable_raw_mode();
            }
        }
    }
    let _guard = RawGuard(is_tty);
    #[cfg(windows)]
    let _vt = is_tty.then(winconsole::VtModeGuard::enable);

    let (mut sock_r, mut sock_w) = c.into_parts();

    #[cfg(unix)]
    let resize_handle = {
        let sock_path = ctx.socket.clone();
        tokio::spawn(async move {
            use tokio::signal::unix::{SignalKind, signal};
            if let Ok(mut sig) = signal(SignalKind::window_change()) {
                while sig.recv().await.is_some() {
                    if let Ok((cols, rows)) = ratatui::crossterm::terminal::size()
                        && let Ok(mut conn) = Client::connect(&sock_path).await
                    {
                        let _ = conn
                            .call::<Value>(
                                method::SHELL_RESIZE,
                                json!({"shell_id": shell_id, "cols": cols, "rows": rows}),
                            )
                            .await;
                    }
                }
            }
        })
    };

    // Windows has no SIGWINCH; poll the console size instead.
    #[cfg(windows)]
    let resize_handle = {
        let sock_path = ctx.socket.clone();
        tokio::spawn(async move {
            let mut last = ratatui::crossterm::terminal::size().ok();
            let mut tick = tokio::time::interval(Duration::from_millis(250));
            loop {
                tick.tick().await;
                let now = ratatui::crossterm::terminal::size().ok();
                if now.is_some() && now != last {
                    last = now;
                    let (cols, rows) = now.unwrap();
                    if let Ok(mut conn) = Client::connect(&sock_path).await {
                        let _ = conn
                            .call::<Value>(
                                method::SHELL_RESIZE,
                                json!({"shell_id": shell_id, "cols": cols, "rows": rows}),
                            )
                            .await;
                    }
                }
            }
        })
    };

    let stdout_task = async {
        let mut out = tokio::io::stdout();
        let mut buf = vec![0u8; 4096];
        loop {
            match sock_r.read(&mut buf).await {
                Ok(0) => break,
                Ok(n) => {
                    if out.write_all(&buf[..n]).await.is_err() || out.flush().await.is_err() {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
    };

    let stdin_task = async {
        let mut stdin = tokio::io::stdin();
        let mut in_buf = vec![0u8; 1024];
        let mut seen_ctrl_a = false;
        loop {
            let n = match stdin.read(&mut in_buf).await {
                Ok(0) => break,
                Ok(n) => n,
                Err(_) => break,
            };
            let chunk = &in_buf[..n];

            if chunk.contains(&0x1d) {
                return Ok(true);
            }

            let mut detached = false;
            let mut filtered = Vec::with_capacity(n);
            for &b in chunk {
                if seen_ctrl_a {
                    seen_ctrl_a = false;
                    if b == b'd' || b == b'D' {
                        detached = true;
                        break;
                    } else if b == 0x01 {
                        filtered.push(0x01);
                    } else {
                        filtered.push(0x01);
                        filtered.push(b);
                    }
                } else if b == 0x01 {
                    seen_ctrl_a = true;
                } else {
                    filtered.push(b);
                }
            }

            if !filtered.is_empty()
                && (sock_w.write_all(&filtered).await.is_err() || sock_w.flush().await.is_err())
            {
                break;
            }

            if detached {
                return Ok(true);
            }
        }
        Ok::<bool, anyhow::Error>(false)
    };

    let detached = tokio::select! {
        _ = stdout_task => false,
        res = stdin_task => res.unwrap_or(false),
    };

    #[cfg(any(unix, windows))]
    resize_handle.abort();

    drop(_guard);

    if detached {
        eprintln!("\r\n[detached from session {shell_id}]");
    } else {
        eprintln!("\r\n[session {shell_id} closed]");
    }

    Ok(ExitCode::SUCCESS)
}

fn print_shell_list(shells: &[ShellInfo]) {
    if shells.is_empty() {
        println!("no active shell sessions");
        return;
    }
    println!(
        "{:<4} {:<24} {:<10} {:>8} {:>8} {:<8} COMMAND",
        "ID", "HOST", "GEOMETRY", "UPTIME", "CLIENTS", "STATE"
    );
    for s in shells {
        let state = if s.alive { "active" } else { "closed" };
        let cmd = s.command.as_deref().unwrap_or("(interactive shell)");
        let geom = format!("{}x{}", s.cols, s.rows);
        let uptime = format!("{}s", s.uptime_secs);
        println!(
            "{:<4} {:<24} {:<10} {:>8} {:>8} {:<8} {}",
            s.id, s.host, geom, uptime, s.attached_clients, state, cmd
        );
    }
}

#[cfg(unix)]
fn exit_code(s: std::process::ExitStatus) -> ExitCode {
    use std::os::unix::process::ExitStatusExt;
    match (s.code(), s.signal()) {
        (Some(c), _) => ExitCode::from(c as u8),
        (None, Some(sig)) => ExitCode::from(128u8.wrapping_add(sig as u8)),
        _ => ExitCode::FAILURE,
    }
}

#[cfg(not(unix))]
fn exit_code(s: std::process::ExitStatus) -> ExitCode {
    match s.code() {
        Some(c) => ExitCode::from(c as u8),
        None => ExitCode::FAILURE,
    }
}

/// `tunnel.up`, with an OpenSSH-style prompt for unknown host keys.
pub(crate) async fn tunnel_up(
    c: &mut Conn,
    p: TunnelUpParams,
    _hk: &HostKeyArgs,
) -> Result<TunnelUpResult> {
    tunnel_up_with(c, p, |d| std::future::ready(confirm_host_key(&d))).await
}

/// [`tunnel_up`] with a caller-supplied confirmation (the TUI must leave raw
/// mode before it can ask on the terminal).
pub(crate) async fn tunnel_up_with<Fut>(
    c: &mut Conn,
    mut p: TunnelUpParams,
    confirm: impl Fn(Value) -> Fut,
) -> Result<TunnelUpResult>
where
    Fut: std::future::Future<Output = Result<bool>>,
{
    loop {
        match c.call::<TunnelUpResult>(method::TUNNEL_UP, &p).await {
            Ok(r) => return Ok(r),
            Err(ClientError::Rpc(e)) if e.code == code::HOST_KEY_UNKNOWN => {
                let d = e.data.unwrap_or_default();
                let fp = d["fingerprint"].as_str().unwrap_or_default().to_string();
                if fp.is_empty() || p.trust_host_key.as_deref() == Some(&fp) {
                    bail!("{}", e.message);
                }
                if !confirm(d.clone()).await? {
                    bail!(
                        "host key rejected; connection aborted and nothing was saved to known_hosts"
                    );
                }
                p.trust_host_key = Some(fp);
            }
            Err(ClientError::Rpc(e)) if e.code == code::HOST_KEY_CHANGED => {
                bail!(
                    "{}\nIf the change is expected, remove the old entry (ssh-keygen -R ...) and retry.",
                    e.message
                )
            }
            Err(e) => return Err(e.into()),
        }
    }
}

pub(crate) fn confirm_host_key(d: &Value) -> Result<bool> {
    if !std::io::stdin().is_terminal() {
        bail!(
            "unknown host key for {}:{} ({} {}); refusing to trust it without a prompt. \
             Connect once from an interactive terminal to confirm it, or add the key to known_hosts beforehand (e.g. ssh-keyscan)",
            d["host"].as_str().unwrap_or("?"),
            d["port"],
            d["algorithm"].as_str().unwrap_or("?"),
            d["fingerprint"].as_str().unwrap_or("?")
        );
    }
    let mut err = std::io::stderr();
    write!(
        err,
        "The authenticity of host '{}:{}' can't be established.\n{} key fingerprint is {}.\nAre you sure you want to continue connecting (yes/no)? ",
        d["host"].as_str().unwrap_or("?"),
        d["port"],
        d["algorithm"].as_str().unwrap_or("?"),
        d["fingerprint"].as_str().unwrap_or("?"),
    )?;
    err.flush()?;
    let mut answer = String::new();
    std::io::stdin().read_line(&mut answer)?;
    Ok(matches!(
        answer.trim().to_ascii_lowercase().as_str(),
        "yes" | "y"
    ))
}

fn abs(p: &Path) -> String {
    std::path::absolute(p)
        .unwrap_or_else(|_| p.to_path_buf())
        .display()
        .to_string()
}

pub(crate) fn parse_port(s: &str) -> Result<u16> {
    s.parse::<u16>()
        .ok()
        .filter(|p| *p != 0)
        .ok_or_else(|| anyhow!("invalid port '{s}'"))
}

/// `PORT` | `HOST:PORT` | `[V6]:PORT`
pub(crate) fn parse_remote(s: &str) -> Result<(String, u16)> {
    match s.rsplit_once(':') {
        None => Ok(("localhost".into(), parse_port(s)?)),
        Some((h, p)) => {
            let h = h.trim_start_matches('[').trim_end_matches(']');
            if h.is_empty() {
                bail!("invalid remote '{s}'");
            }
            Ok((h.to_string(), parse_port(p)?))
        }
    }
}

/// `HOST:PORT` | `HOST:REMOTE_HOST:PORT` (REMOTE_HOST may be `[v6]`).
fn parse_exec_tunnel(s: &str) -> Result<(String, String, u16)> {
    let (rest, port) = s
        .rsplit_once(':')
        .ok_or_else(|| anyhow!("--tunnel '{s}': expected HOST:PORT or HOST:REMOTE_HOST:PORT"))?;
    let port = parse_port(port)?;
    let (host, rhost) = if let Some(open) = rest.strip_suffix(']').and_then(|r| r.rfind('[')) {
        let host = rest[..open].strip_suffix(':').unwrap_or(&rest[..open]);
        (host, &rest[open + 1..rest.len() - 1])
    } else {
        match rest.rsplit_once(':') {
            Some((h, r)) => (h, r),
            None => (rest, "localhost"),
        }
    };
    if host.is_empty() || rhost.is_empty() {
        bail!("--tunnel '{s}': empty host");
    }
    Ok((host.to_string(), rhost.to_string(), port))
}

#[cfg(unix)]
fn spawn_daemon(socket: &Path) -> Result<()> {
    use std::os::unix::process::CommandExt;
    let exe = std::env::current_exe().context("cannot locate termaxal executable")?;
    let log = paths::log_path();
    if let Some(dir) = log.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let logf = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log)?;
    let mut cmd = std::process::Command::new(exe);
    cmd.args(["daemon", "run"])
        .env("TERMAXAL_SOCKET", socket)
        .stdin(std::process::Stdio::null())
        .stdout(logf.try_clone()?)
        .stderr(logf);
    // SAFETY: setsid is async-signal-safe; detaches from our terminal so
    // closing the shell or Ctrl-C does not take the daemon down.
    unsafe {
        cmd.pre_exec(|| {
            libc::setsid();
            Ok(())
        });
    }
    cmd.spawn().context("failed to spawn termaxald")?;
    Ok(())
}

/// Windows: start `termaxal daemon run` with no console (DETACHED_PROCESS) in
/// its own process group, so closing the launching terminal or Ctrl-C there
/// does not take it down. Output goes to the log file, as on Unix.
#[cfg(windows)]
fn spawn_daemon(socket: &Path) -> Result<()> {
    use std::os::windows::process::CommandExt;
    const DETACHED_PROCESS: u32 = 0x0000_0008;
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
    let exe = std::env::current_exe().context("cannot locate termaxal executable")?;
    let log = paths::log_path();
    if let Some(dir) = log.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let logf = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log)?;
    std::process::Command::new(exe)
        .args(["daemon", "run"])
        .env("TERMAXAL_SOCKET", socket)
        .stdin(std::process::Stdio::null())
        .stdout(logf.try_clone()?)
        .stderr(logf)
        .creation_flags(DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP)
        .spawn()
        .context("failed to spawn termaxald")?;
    Ok(())
}

#[cfg(not(any(unix, windows)))]
fn spawn_daemon(_socket: &Path) -> Result<()> {
    bail!("Background daemon auto-spawning is not supported on this platform");
}

/// Has the daemon's endpoint gone away (after `daemon stop`)? On Windows
/// probing a pipe path with `exists()` would itself open a pipe connection,
/// so test by connecting instead.
async fn daemon_gone(socket: &Path) -> bool {
    #[cfg(windows)]
    {
        matches!(Client::connect(socket).await, Err(e) if e.kind() == std::io::ErrorKind::NotFound)
    }
    #[cfg(not(windows))]
    {
        !socket.exists()
    }
}

/// `termaxal daemon bridge`: see [`DaemonCmd::Bridge`].
async fn ipc_bridge(ctx: &Ctx) -> Result<ExitCode> {
    let conn = ctx.connect().await?;
    let (mut from_daemon, mut to_daemon) = conn.into_parts();
    let mut out = tokio::io::stdout();
    out.write_all(b"TERMAXAL-BRIDGE-READY\n").await?;
    out.flush().await?;
    let mut inp = tokio::io::stdin();
    // tokio::io::copy flushes whenever the source has nothing more buffered,
    // so interactive traffic is not held back.
    // stdin EOF only ends the upload: half-close towards the daemon and keep
    // relaying until it closes, so replies to the last requests still arrive.
    let up = async {
        let _ = tokio::io::copy(&mut inp, &mut to_daemon).await;
        let _ = to_daemon.shutdown().await;
        std::future::pending::<()>().await
    };
    let down = tokio::io::copy(&mut from_daemon, &mut out);
    tokio::select! {
        _ = up => {}
        _ = down => {}
    }
    Ok(ExitCode::SUCCESS)
}

async fn wait_for_daemon(socket: &Path) -> Result<Conn> {
    let mut last = None;
    for _ in 0..100 {
        match Client::connect(socket).await {
            Ok(c) => return Ok(c),
            Err(e) => last = Some(e),
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    Err(anyhow!(
        "daemon did not come up at {} ({}); see {}",
        socket.display(),
        last.map(|e| e.to_string()).unwrap_or_default(),
        paths::log_path().display()
    ))
}

pub(crate) fn human_bytes(n: u64) -> String {
    const U: [&str; 5] = ["B", "K", "M", "G", "T"];
    let mut v = n as f64;
    let mut i = 0;
    while v >= 1024.0 && i < U.len() - 1 {
        v /= 1024.0;
        i += 1;
    }
    if i == 0 {
        format!("{n}B")
    } else {
        format!("{v:.1}{}", U[i])
    }
}

fn print_up(r: &TunnelUpResult) {
    let t = &r.tunnel;
    let how = if r.created { "opened" } else { "reusing" };
    match t.kind {
        TunnelKind::Dynamic => println!(
            "{how} tunnel {} (-D): socks5://{}:{} -> {}  (lease {})",
            t.id, t.bind, t.local_port, t.host, r.lease_id
        ),
        TunnelKind::Remote => println!(
            "{how} tunnel {} (-R): {} {}:{} -> {}:{}  (lease {})",
            t.id, t.host, t.remote_host, t.remote_port, t.bind, t.local_port, r.lease_id
        ),
        TunnelKind::Local => println!(
            "{how} tunnel {} (-L): {}:{} -> {} -> {}:{}  (lease {})",
            t.id, t.bind, t.local_port, t.host, t.remote_host, t.remote_port, r.lease_id
        ),
    }
    if t.port_reassigned {
        println!("note: requested port was busy; using {}", t.local_port);
    }
}

fn print_tunnels(ts: &[TunnelInfo]) {
    if ts.is_empty() {
        println!("no tunnels");
        return;
    }
    println!(
        "{:<4} {:<4} {:<22} {:<24} {:<22} {:>6} {:>9} {:>8} {:>8}",
        "ID", "MODE", "LOCAL", "VIA", "REMOTE", "LEASES", "CONN", "UP", "DOWN"
    );
    for t in ts {
        let leases = if t.persistent_leases > 0 {
            format!("{}({}p)", t.leases, t.persistent_leases)
        } else {
            t.leases.to_string()
        };
        let remote = match t.kind {
            TunnelKind::Dynamic => "socks5 (*:*)".to_string(),
            _ => format!("{}:{}", t.remote_host, t.remote_port),
        };
        println!(
            "{:<4} {:<4} {:<22} {:<24} {:<22} {:>6} {:>9} {:>8} {:>8}",
            t.id,
            t.kind.flag(),
            format!("{}:{}", t.bind, t.local_port),
            t.alias,
            remote,
            leases,
            format!("{}/{}", t.active_connections, t.total_connections),
            human_bytes(t.bytes_up),
            human_bytes(t.bytes_down),
        );
        if let Some(e) = &t.last_error {
            println!("     last error: {e}");
        }
    }
}

fn prompt_password(prompt: &str) -> Result<String> {
    eprint!("{prompt}");
    std::io::stderr().flush()?;
    #[cfg(unix)]
    {
        use std::os::fd::AsRawFd;
        let fd = std::io::stdin().as_raw_fd();
        let mut termios: libc::termios = unsafe { std::mem::zeroed() };
        if unsafe { libc::tcgetattr(fd, &mut termios) } == 0 {
            let mut raw = termios;
            raw.c_lflag &= !libc::ECHO;
            raw.c_lflag |= libc::ECHONL;
            unsafe { libc::tcsetattr(fd, libc::TCSANOW, &raw) };
            let mut line = String::new();
            let res = std::io::stdin().read_line(&mut line);
            unsafe { libc::tcsetattr(fd, libc::TCSANOW, &termios) };
            res?;
            return Ok(line.trim_end_matches(['\r', '\n']).to_string());
        }
    }
    #[cfg(windows)]
    if let Some(res) = winconsole::read_line_no_echo() {
        return Ok(res?.trim_end_matches(['\r', '\n']).to_string());
    }
    let mut line = String::new();
    std::io::stdin().read_line(&mut line)?;
    Ok(line.trim_end_matches(['\r', '\n']).to_string())
}

async fn vault_cmd(ctx: &Ctx, cmd: VaultCmd) -> Result<ExitCode> {
    let mut c = ctx.connect().await?;
    match cmd {
        VaultCmd::Status => {
            let s: VaultStatus = c.call(method::VAULT_STATUS, json!({})).await?;
            ctx.print(&s, || {
                println!("Vault Path:     {}", s.path);
                println!(
                    "Initialized:    {}",
                    if s.initialized {
                        "yes"
                    } else {
                        "no (run 'termaxal vault init')"
                    }
                );
                println!(
                    "Status:         {}",
                    if s.unlocked { "UNLOCKED" } else { "LOCKED" }
                );
                if s.unlocked {
                    println!("Hosts:          {}", s.host_count);
                    println!("Presets:        {}", s.preset_count);
                    println!("Credentials:    {}", s.credential_count);
                }
            });
        }
        VaultCmd::Init { passphrase } => {
            let pass = match passphrase {
                Some(p) => p,
                None => {
                    let p1 = prompt_password("Enter new vault master passphrase: ")?;
                    let p2 = prompt_password("Confirm vault master passphrase: ")?;
                    if p1 != p2 {
                        anyhow::bail!("passphrases do not match");
                    }
                    p1
                }
            };
            let r: Value = c
                .call(method::VAULT_INIT, json!({"passphrase": pass}))
                .await?;
            ctx.print(&r, || {
                println!("Vault successfully initialized and unlocked.")
            });
        }
        VaultCmd::Unlock { passphrase } => {
            let pass = match passphrase {
                Some(p) => p,
                None => prompt_password("Enter vault master passphrase: ")?,
            };
            let s: VaultStatus = c
                .call(method::VAULT_UNLOCK, json!({"passphrase": pass}))
                .await?;
            ctx.print(&s, || {
                println!(
                    "Vault unlocked (hosts: {}, presets: {}, credentials: {}).",
                    s.host_count, s.preset_count, s.credential_count
                )
            });
        }
        VaultCmd::Lock => {
            let r: Value = c.call(method::VAULT_LOCK, json!({})).await?;
            ctx.print(&r, || println!("Vault locked."));
        }
        VaultCmd::List => {
            let data: VaultData = c.call(method::VAULT_LIST, json!({})).await?;
            ctx.print(&data, || {
                println!("=== Hosts ({}) ===", data.hosts.len());
                for h in &data.hosts {
                    let user_prefix = h
                        .user
                        .as_deref()
                        .map(|u| format!("{u}@"))
                        .unwrap_or_default();
                    let key_info = h
                        .identity_file
                        .as_deref()
                        .map(|k| format!(" [key: {k}]"))
                        .unwrap_or_default();
                    let tags = if h.tags.is_empty() {
                        String::new()
                    } else {
                        format!(" tags: [{}]", h.tags.join(", "))
                    };
                    println!(
                        "  {:<15} {}{}:{}{}{}",
                        h.alias, user_prefix, h.hostname, h.port, key_info, tags
                    );
                }
                println!("\n=== Presets ({}) ===", data.presets.len());
                for p in &data.presets {
                    println!("  {} -> {}", p.name, p.target);
                    for f in &p.forwards {
                        match f.kind {
                            TunnelKind::Local => println!(
                                "    -L {}:{} -> {}:{}",
                                f.bind,
                                f.local_port.unwrap_or(0),
                                f.remote_host,
                                f.remote_port
                            ),
                            TunnelKind::Remote => println!(
                                "    -R {}:{} <- local:{}",
                                f.remote_host,
                                f.remote_port,
                                f.local_port.unwrap_or(0)
                            ),
                            TunnelKind::Dynamic => {
                                println!("    -D {}:{} (SOCKS5)", f.bind, f.local_port.unwrap_or(0))
                            }
                        }
                    }
                }
                println!("\n=== Credentials ({}) ===", data.credentials.len());
                for k in data.credentials.keys() {
                    println!("  {:<20} [encrypted secret]", k);
                }
            });
        }
        VaultCmd::AddHost {
            alias,
            hostname,
            port,
            user,
            identity,
            tags,
        } => {
            let host = VaultHost {
                alias: alias.clone(),
                hostname,
                port,
                user,
                identity_file: identity.as_ref().map(|p| abs(p)),
                tags,
            };
            let r: Value = c.call(method::VAULT_ADD_HOST, &host).await?;
            ctx.print(&r, || println!("Host '{alias}' saved to vault."));
        }
        VaultCmd::RmHost { alias } => {
            let r: Value = c
                .call(method::VAULT_REMOVE_HOST, json!({"alias": alias}))
                .await?;
            let removed = r.get("removed").and_then(|v| v.as_bool()).unwrap_or(false);
            ctx.print(&r, || {
                if removed {
                    println!("Host '{alias}' removed from vault.");
                } else {
                    println!("Host '{alias}' not found in vault.");
                }
            });
        }
        VaultCmd::AddPreset {
            name,
            host,
            forwards,
            socks,
            remotes,
        } => {
            let mut fwds = Vec::new();
            for f in forwards {
                fwds.push(VaultPresetForward::parse_spec(TunnelKind::Local, &f)?);
            }
            for s in socks {
                fwds.push(VaultPresetForward::dynamic(s));
            }
            for r in remotes {
                fwds.push(VaultPresetForward::parse_spec(TunnelKind::Remote, &r)?);
            }
            let preset = VaultPreset {
                name: name.clone(),
                target: host,
                forwards: fwds,
            };
            let r: Value = c.call(method::VAULT_ADD_PRESET, &preset).await?;
            ctx.print(&r, || println!("Preset '{name}' saved to vault."));
        }
        VaultCmd::RmPreset { name } => {
            let r: Value = c
                .call(method::VAULT_REMOVE_PRESET, json!({"name": name}))
                .await?;
            let removed = r.get("removed").and_then(|v| v.as_bool()).unwrap_or(false);
            ctx.print(&r, || {
                if removed {
                    println!("Preset '{name}' removed from vault.");
                } else {
                    println!("Preset '{name}' not found in vault.");
                }
            });
        }
        VaultCmd::Apply { name, hold } => {
            let params = VaultApplyPresetParams {
                name: name.clone(),
                persist: !hold,
            };
            let results: Vec<TunnelUpResult> = c.call(method::VAULT_APPLY_PRESET, &params).await?;
            ctx.print(&results, || {
                println!(
                    "Applied preset '{name}': spun up {} tunnel(s):",
                    results.len()
                );
                for r in &results {
                    print_up(r);
                }
            });
            if hold && !results.is_empty() {
                println!("Holding preset tunnels open. Press Ctrl-C to release all.");
                let (tx, rx) = tokio::sync::oneshot::channel::<()>();
                tokio::spawn(async move {
                    let _ = tokio::signal::ctrl_c().await;
                    let _ = tx.send(());
                });
                let _ = rx.await;
                println!("\nCtrl-C received, releasing preset leases...");
                for r in &results {
                    let _ = c
                        .call::<ReleaseResult>(
                            method::TUNNEL_RELEASE,
                            json!({"lease_id": r.lease_id}),
                        )
                        .await;
                }
                println!("All preset tunnels closed.");
            }
        }
        VaultCmd::SetSecret { key, value } => {
            let val = match value {
                Some(v) => v,
                None => prompt_password(&format!("Enter secret for '{key}': "))?,
            };
            let r: Value = c
                .call(
                    method::VAULT_SET_CREDENTIAL,
                    json!({"key": key, "value": val}),
                )
                .await?;
            ctx.print(&r, || println!("Credential '{key}' saved."));
        }
        VaultCmd::GetSecret { key } => {
            let r: Value = c
                .call(method::VAULT_GET_CREDENTIAL, json!({"key": key}))
                .await?;
            let val = r.get("value").and_then(|v| v.as_str());
            match val {
                Some(s) => {
                    if ctx.json {
                        println!("{}", serde_json::to_string(&r)?);
                    } else {
                        println!("{s}");
                    }
                }
                None => {
                    eprintln!("credential '{key}' not found");
                    return Ok(ExitCode::from(1));
                }
            }
        }
        VaultCmd::RmSecret { key } => {
            let r: Value = c
                .call(method::VAULT_REMOVE_CREDENTIAL, json!({"key": key}))
                .await?;
            let removed = r.get("removed").and_then(|v| v.as_bool()).unwrap_or(false);
            ctx.print(&r, || {
                if removed {
                    println!("Credential '{key}' removed.");
                } else {
                    println!("Credential '{key}' not found.");
                }
            });
        }
        VaultCmd::Passwd => {
            let old_pass = prompt_password("Enter current vault master passphrase: ")?;
            let new_pass = prompt_password("Enter new vault master passphrase: ")?;
            let confirm = prompt_password("Confirm new vault master passphrase: ")?;
            if new_pass != confirm {
                anyhow::bail!("new passphrases do not match");
            }
            let r: Value = c
                .call(
                    method::VAULT_CHANGE_PASSPHRASE,
                    json!({
                        "old_passphrase": old_pass,
                        "new_passphrase": new_pass,
                    }),
                )
                .await?;
            ctx.print(&r, || {
                println!("Vault master passphrase changed successfully.")
            });
        }
        VaultCmd::Sync(sync_cmd) => match sync_cmd {
            VaultSyncCmd::Status => {
                let st: VaultSyncStatus = c.call(method::VAULT_SYNC_STATUS, json!({})).await?;
                ctx.print(&st, || {
                    println!(
                        "Configured:     {}",
                        if st.configured {
                            "yes"
                        } else {
                            "no (run 'termaxal vault sync config')"
                        }
                    );
                    if let Some(cfg) = &st.config {
                        match cfg {
                            VaultSyncConfig::Git { remote_url, branch } => {
                                println!("Backend:        Git ({branch})");
                                println!("Remote:         {remote_url}");
                            }
                            VaultSyncConfig::File { destination_path } => {
                                println!("Backend:        File");
                                println!("Destination:    {destination_path}");
                            }
                        }
                    }
                    if let Some(ts) = st.last_synced_at {
                        println!("Last Synced:    {}", format_time(ts));
                    }
                    if let Some(err) = &st.last_error {
                        println!("Last Error:     {err}");
                    }
                });
            }
            VaultSyncCmd::Config { git, branch, file } => {
                let cfg = match (git, file) {
                    (Some(url), None) => VaultSyncConfig::Git {
                        remote_url: url,
                        branch,
                    },
                    (None, Some(f)) => VaultSyncConfig::File {
                        destination_path: abs(&f),
                    },
                    (Some(_), Some(_)) => anyhow::bail!("specify either --git or --file, not both"),
                    (None, None) => anyhow::bail!("specify either --git <url> or --file <path>"),
                };
                let st: VaultSyncStatus = c.call(method::VAULT_SYNC_CONFIG, &cfg).await?;
                ctx.print(&st, || {
                    println!("Remote vault synchronization configured successfully.")
                });
            }
            VaultSyncCmd::Push => {
                let r: Value = c.call(method::VAULT_SYNC_PUSH, json!({})).await?;
                ctx.print(&r, || {
                    println!("Vault successfully pushed to remote backend.")
                });
            }
            VaultSyncCmd::Pull => {
                let r: Value = c.call(method::VAULT_SYNC_PULL, json!({})).await?;
                let updated = r.get("updated").and_then(|v| v.as_bool()).unwrap_or(false);
                ctx.print(&r, || {
                    if updated {
                        println!("Vault successfully pulled from remote backend and updated.");
                    } else {
                        println!("Vault is already up to date.");
                    }
                });
            }
        },
    }
    Ok(ExitCode::SUCCESS)
}

async fn handoff_cmd(ctx: &Ctx, cmd: HandoffCmd) -> Result<ExitCode> {
    let mut c = ctx.connect().await?;
    match cmd {
        HandoffCmd::Create {
            host,
            command,
            cwd,
            shell,
        } => {
            let res: HandoffCreateResult = c
                .call(
                    method::HANDOFF_CREATE,
                    HandoffCreateParams {
                        host: host.clone(),
                        command,
                        cwd,
                        shell_id: shell,
                        active_tunnels: vec![],
                    },
                )
                .await?;
            ctx.print(&res, || {
                println!("Handoff session created!");
                println!("  URI:   {}", res.uri);
                println!("  Token: {}", res.token);
                println!("  TTL:   {}s (24 hours)", res.expires_in_secs);
                println!();
                println!("To resume on another machine or device, run:");
                println!("  termaxal handoff resume {}", res.token);
            });
        }
        HandoffCmd::Resume { token } => {
            let payload: termaxal_core::handoff::HandoffPayload = c
                .call(
                    method::HANDOFF_RESOLVE,
                    HandoffResolveParams {
                        token: token.clone(),
                    },
                )
                .await?;
            ctx.print(&payload, || {
                println!("Resuming handoff session:");
                println!("  Target Host: {}", payload.host);
                if let Some(cmd) = &payload.command {
                    println!("  Command:     {}", cmd);
                }
                if let Some(cwd) = &payload.cwd {
                    println!("  CWD:         {}", cwd);
                }
                if let Some(id) = payload.shell_id {
                    println!("  Shell ID:    #{}", id);
                }
            });
            if let Some(id) = payload.shell_id {
                return shell_cmd(ctx, ShellCmd::Attach { id }).await;
            } else {
                return shell_cmd(
                    ctx,
                    ShellCmd::Connect {
                        host: payload.host,
                        new: false,
                        command: payload.command,
                        hk: HostKeyArgs {
                            accept_new: false,
                            identity: None,
                        },
                    },
                )
                .await;
            }
        }
    }
    Ok(ExitCode::SUCCESS)
}

async fn probe_cmd(ctx: &Ctx, args: ProbeArgs) -> Result<ExitCode> {
    if args.interfaces {
        let ifaces = match Client::connect(&ctx.socket).await {
            Ok(mut c) => {
                c.call::<Vec<termaxal_core::probe::NetworkInterfaceInfo>>(
                    method::PROBE_INTERFACES,
                    json!({}),
                )
                .await?
            }
            Err(_) => termaxal_core::probe::detect_interfaces(),
        };
        ctx.print(&ifaces, || {
            println!(
                "{:<16} {:<12} {:<6} {:<24} LABEL",
                "INTERFACE", "KIND", "UP", "IP(S)"
            );
            println!("{}", "-".repeat(78));
            for iface in &ifaces {
                let ips = if iface.ips.is_empty() {
                    "-".into()
                } else {
                    iface.ips.join(", ")
                };
                println!(
                    "{:<16} {:<12} {:<6} {:<24} {}",
                    iface.name,
                    iface.kind,
                    if iface.is_up { "yes" } else { "no" },
                    ips,
                    iface.label
                );
            }
        });
        return Ok(ExitCode::SUCCESS);
    }

    let scan_params = termaxal_core::probe::ProbeScanParams {
        port: Some(args.port),
        timeout_ms: Some(args.timeout),
        custom_targets: args.target,
        scan_subnet: !args.no_subnet,
    };

    let result = match Client::connect(&ctx.socket).await {
        Ok(mut c) => {
            c.call::<termaxal_core::probe::ProbeScanResult>(method::PROBE_SCAN, &scan_params)
                .await?
        }
        Err(_) => termaxal_core::probe::run_probe_scan(scan_params).await?,
    };

    ctx.print(&result, || {
        println!("=== Detected Network Interfaces & VPNs ===");
        println!("{:<16} {:<12} {:<24} LABEL", "INTERFACE", "TYPE", "IP(S)");
        println!("{}", "-".repeat(74));
        for iface in &result.interfaces {
            let ips = if iface.ips.is_empty() {
                "-".into()
            } else {
                iface.ips.join(", ")
            };
            println!(
                "{:<16} {:<12} {:<24} {}",
                iface.name, iface.kind, ips, iface.label
            );
        }
        println!();

        println!(
            "=== Discovered Open SSH Servers (scanned {} candidate hosts in {}ms) ===",
            result.scanned_hosts_count, result.duration_ms
        );
        if result.discovered_targets.is_empty() {
            println!("No open SSH servers discovered on detected interfaces/subnets.");
            println!("Tip: Ensure target machines are running sshd and reachable over LAN/VPN.");
        } else {
            println!(
                "{:<22} {:<10} {:<10} {:<16} BANNER",
                "HOST:PORT", "KIND", "LATENCY", "SUGGESTED ALIAS"
            );
            println!("{}", "-".repeat(84));
            for t in &result.discovered_targets {
                let addr = format!("{}:{}", t.host, t.port);
                let lat = format!("{}ms", t.latency_ms);
                let banner = t.banner.as_deref().unwrap_or("-");
                println!(
                    "{:<22} {:<10} {:<10} {:<16} {}",
                    addr, t.network_kind, lat, t.alias_suggestion, banner
                );
            }
            println!(
                "\nQuick connect: run `termaxal shell <host>` or use the interactive TUI / GUI."
            );
        }
    });

    Ok(ExitCode::SUCCESS)
}

async fn key_cmd(ctx: &Ctx, cmd: KeyCmd) -> Result<ExitCode> {
    match cmd {
        KeyCmd::List => {
            let keys = match Client::connect(&ctx.socket).await {
                Ok(mut c) => {
                    c.call::<Vec<termaxal_core::keymgr::SshKeyInfo>>(method::KEY_LIST, json!({}))
                        .await?
                }
                Err(_) => termaxal_core::keymgr::list_keys(None)?,
            };
            ctx.print(&keys, || {
                if keys.is_empty() {
                    println!("No SSH keys found in ~/.ssh/.");
                    println!("Generate a new Ed25519 key pair: `termaxal key gen`");
                    return;
                }
                println!(
                    "{:<16} {:<10} {:<24} {:<48} PUBLIC KEY PATH",
                    "KEY NAME", "ALGORITHM", "COMMENT", "FINGERPRINT"
                );
                println!("{}", "-".repeat(110));
                for k in &keys {
                    let pub_p = k.pub_path.as_deref().unwrap_or("-");
                    println!(
                        "{:<16} {:<10} {:<24} {:<48} {}",
                        k.name, k.algorithm, k.comment, k.fingerprint, pub_p
                    );
                }
            });
        }
        KeyCmd::Gen {
            algo,
            name,
            comment,
            passphrase,
        } => {
            let p = termaxal_core::keymgr::KeyGenParams {
                algorithm: Some(algo),
                name,
                comment,
                passphrase,
                save_to_disk: true,
                directory: None,
            };
            let res = match Client::connect(&ctx.socket).await {
                Ok(mut c) => {
                    c.call::<termaxal_core::keymgr::KeyGenResult>(method::KEY_GENERATE, &p)
                        .await?
                }
                Err(_) => termaxal_core::keymgr::generate_key_pair(p)?,
            };
            ctx.print(&res, || {
                println!("Successfully generated new {} key pair!", res.key.algorithm);
                println!("  Private key: {}", res.key.path);
                if let Some(pub_p) = &res.key.pub_path {
                    println!("  Public key:  {}", pub_p);
                }
                println!("  Fingerprint: {}", res.key.fingerprint);
                println!("  Comment:     {}", res.key.comment);
                println!(
                    "\nPublic Key (authorized_keys line):\n{}",
                    res.authorized_keys_line
                );
                println!("\nDistribution Helper:\n  {}", res.distribution_cmd);
            });
        }
        KeyCmd::Export {
            name_or_path,
            authorized_keys,
            copy_id,
        } => {
            let res = match Client::connect(&ctx.socket).await {
                Ok(mut c) => {
                    c.call::<termaxal_core::keymgr::KeyExportResult>(
                        method::KEY_EXPORT,
                        json!({"name_or_path": name_or_path}),
                    )
                    .await?
                }
                Err(_) => termaxal_core::keymgr::export_key(&name_or_path)?,
            };
            if authorized_keys {
                println!("{}", res.authorized_keys_line);
                return Ok(ExitCode::SUCCESS);
            }
            if copy_id {
                println!("{}", res.ssh_copy_id_cmd);
                return Ok(ExitCode::SUCCESS);
            }
            ctx.print(&res, || {
                println!("=== SSH Public Key Export ===");
                println!("Key Name:    {}", res.name);
                println!("Algorithm:   {}", res.algorithm);
                println!("Fingerprint: {}", res.fingerprint);
                println!("Comment:     {}", res.comment);
                println!(
                    "\n[1] OpenSSH public key (for authorized_keys):\n{}",
                    res.authorized_keys_line
                );
                println!("\n[2] Quick copy-id command:\n{}", res.ssh_copy_id_cmd);
                println!(
                    "\n[3] Direct remote install script:\n{}",
                    res.install_script
                );
            });
        }
        KeyCmd::Setup {
            host,
            key,
            new_key,
            no_generate,
            accept_new: _,
        } => {
            let res = run_key_setup_interactive(ctx, &host, key, new_key, !no_generate).await?;
            ctx.print(&res, || {
                let status = if res.already_installed {
                    "already installed"
                } else {
                    "installed"
                };
                println!(
                    "SSH key '{}' {} on {}@{}",
                    res.key_name, status, res.user, res.host
                );
                if res.generated_new_key {
                    println!("  Generated key: {}", res.key_path);
                } else {
                    println!("  Key path:      {}", res.key_path);
                }
                println!("  Fingerprint:   {}", res.fingerprint);
                println!(
                    "  Verification:  {}",
                    if res.verified {
                        "passed (key-based login works)"
                    } else {
                        "skipped (key may require passphrase or manual check)"
                    }
                );
            });
        }
    }
    Ok(ExitCode::SUCCESS)
}

fn rpc_allows_password(data: Option<&Value>) -> bool {
    let Some(methods) = data
        .and_then(|d| d.get("methods"))
        .and_then(|m| m.as_array())
    else {
        return false;
    };
    methods.iter().any(|m| {
        m.as_str().is_some_and(|s| {
            let low = s.to_ascii_lowercase();
            low.contains("password") || low.contains("keyboard")
        })
    })
}

fn confirm_key_setup(host: &str) -> Result<bool> {
    let mut err = std::io::stderr();
    write!(
        err,
        "No authorized SSH key for '{host}'. Set up your SSH key now with a one-time password (yes/no)? "
    )?;
    err.flush()?;
    let mut line = String::new();
    std::io::stdin().read_line(&mut line)?;
    let ans = line.trim().to_ascii_lowercase();
    Ok(ans == "y" || ans == "yes")
}

async fn run_key_setup_interactive(
    ctx: &Ctx,
    host: &str,
    key: Option<String>,
    force_generate: bool,
    generate_if_missing: bool,
) -> Result<termaxal_core::KeyInstallResult> {
    let password = prompt_password(&format!("One-time SSH password for {host}: "))?;
    if password.is_empty() {
        bail!("password cannot be empty");
    }
    let mut trust: Option<String> = None;
    loop {
        let params = termaxal_core::KeyInstallParams {
            host: host.to_string(),
            password: password.clone(),
            key_name_or_path: key.clone(),
            generate_if_missing,
            force_generate,
            key_passphrase: None,
            trust_host_key: trust.clone(),
        };
        let call_res: std::result::Result<termaxal_core::KeyInstallResult, ClientError> =
            match Client::connect(&ctx.socket).await {
                Ok(mut c) => c.call(method::KEY_INSTALL, &params).await,
                Err(_) => {
                    let engine =
                        termaxal_core::Engine::new(termaxal_core::EngineConfig::from_env());
                    engine
                        .install_key(params)
                        .await
                        .map_err(|e| ClientError::Rpc(termaxal_core::protocol::RpcError::from(e)))
                }
            };
        match call_res {
            Ok(res) => return Ok(res),
            Err(ClientError::Rpc(e)) if e.code == code::HOST_KEY_UNKNOWN => {
                let d = e.data.unwrap_or_default();
                let fp = d["fingerprint"].as_str().unwrap_or_default().to_string();
                if fp.is_empty() || trust.as_deref() == Some(&fp) {
                    bail!("{}", e.message);
                }
                if !confirm_host_key(&d)? {
                    bail!(
                        "host key rejected; connection aborted and nothing was saved to known_hosts"
                    );
                }
                trust = Some(fp);
            }
            Err(ClientError::Rpc(e)) if e.code == code::HOST_KEY_CHANGED => {
                bail!(
                    "{}\nIf the change is expected, remove the old entry (ssh-keygen -R ...) and retry.",
                    e.message
                )
            }
            Err(e) => return Err(e.into()),
        }
    }
}

async fn import_cmd(ctx: &Ctx, args: ImportArgs) -> Result<ExitCode> {
    if args.scan_desktop {
        let report = match Client::connect(&ctx.socket).await {
            Ok(mut c) => {
                c.call::<termaxal_core::DesktopScanReport>(method::IMPORT_SCAN_DESKTOP, json!({}))
                    .await?
            }
            Err(_) => termaxal_core::scan_desktop(),
        };

        ctx.print(&report, || {
            println!("=== Desktop Auto-Discovery ===");
            if let Some(cfg) = &report.ssh_config_path {
                println!("OpenSSH Config:   {}", cfg);
            }
            println!("Hosts Found:      {}", report.hosts.len());
            println!("SSH Keys Found:   {}", report.keys.len());
            println!("PuTTY Sessions:   {}", report.putty_sessions_found);
            println!();

            if !report.hosts.is_empty() {
                println!(
                    "{:<20} {:<24} {:<6} {:<12} TAGS",
                    "ALIAS", "HOSTNAME", "PORT", "USER"
                );
                println!("{}", "-".repeat(78));
                for h in &report.hosts {
                    let u = h.user.as_deref().unwrap_or("-");
                    let tags = if h.tags.is_empty() {
                        "-".into()
                    } else {
                        h.tags.join(",")
                    };
                    println!(
                        "{:<20} {:<24} {:<6} {:<12} {}",
                        h.alias, h.hostname, h.port, u, tags
                    );
                }
            }
            if !report.keys.is_empty() {
                println!("\nDiscovered Keys:");
                for k in &report.keys {
                    let p = k.path.as_deref().unwrap_or("-");
                    println!("  * {} ({}) -> {}", k.name, k.algorithm, p);
                }
            }
        });

        if !args.dry_run && !report.hosts.is_empty() && args.to_vault {
            let commit_params = termaxal_core::protocol::ImportCommitParams {
                hosts: report.hosts,
                presets: Vec::new(),
                to_vault: true,
                to_ssh_config: false,
            };
            let res = match Client::connect(&ctx.socket).await {
                Ok(mut c) => {
                    c.call::<termaxal_core::protocol::ImportCommitResult>(
                        method::IMPORT_COMMIT,
                        &commit_params,
                    )
                    .await?
                }
                Err(_) => {
                    let vm = termaxal_core::VaultManager::new_default();
                    if vm.is_unlocked() {
                        let count = vm.add_hosts(commit_params.hosts)?;
                        termaxal_core::protocol::ImportCommitResult {
                            hosts_imported: count,
                            presets_imported: 0,
                            saved_to_vault: true,
                            saved_to_ssh_config: false,
                            notes: vec![format!("Saved {count} hosts into local vault.")],
                        }
                    } else {
                        termaxal_core::protocol::ImportCommitResult {
                                hosts_imported: 0,
                                presets_imported: 0,
                                saved_to_vault: false,
                                saved_to_ssh_config: false,
                                notes: vec!["Vault is locked or uninitialized; run `termaxal vault unlock` first or pass --to-ssh-config".into()],
                            }
                    }
                }
            };
            for note in res.notes {
                println!("{note}");
            }
        }
        return Ok(ExitCode::SUCCESS);
    }

    let file_path = match &args.file {
        Some(p) => p,
        None => {
            anyhow::bail!("Specify a file to import or use --scan-desktop");
        }
    };

    let content = std::fs::read_to_string(file_path)
        .with_context(|| format!("Failed to read file: {}", file_path.display()))?;

    let file_hint = file_path.file_name().and_then(|s| s.to_str());

    let fmt = if args.format == "auto" {
        termaxal_core::detect_format(&content, file_hint)
    } else {
        args.format.parse::<termaxal_core::ImportFormat>()?
    };

    let parsed =
        termaxal_core::parse_import(&content, fmt, Some(&file_path.display().to_string()))?;

    ctx.print(&parsed, || {
        println!(
            "=== Imported from {} (Format: {:?}) ===",
            file_path.display(),
            fmt
        );
        println!("Hosts:    {}", parsed.hosts.len());
        println!("Presets:  {}", parsed.presets.len());
        println!();
        if !parsed.hosts.is_empty() {
            println!(
                "{:<20} {:<24} {:<6} {:<12} TAGS",
                "ALIAS", "HOSTNAME", "PORT", "USER"
            );
            println!("{}", "-".repeat(78));
            for h in &parsed.hosts {
                let u = h.user.as_deref().unwrap_or("-");
                let tags = if h.tags.is_empty() {
                    "-".into()
                } else {
                    h.tags.join(",")
                };
                println!(
                    "{:<20} {:<24} {:<6} {:<12} {}",
                    h.alias, h.hostname, h.port, u, tags
                );
            }
        }
        if !parsed.presets.is_empty() {
            println!("\nPort-Forward Presets (from mobile/backup):");
            for p in &parsed.presets {
                println!(
                    "  * {} (Target: {}) -> {} forward(s)",
                    p.name,
                    p.target,
                    p.forwards.len()
                );
            }
        }
    });

    if args.dry_run {
        println!("\nDry run: no changes saved.");
        return Ok(ExitCode::SUCCESS);
    }

    let commit_params = termaxal_core::protocol::ImportCommitParams {
        hosts: parsed.hosts,
        presets: parsed.presets,
        to_vault: args.to_vault,
        to_ssh_config: args.to_ssh_config,
    };

    let res = match Client::connect(&ctx.socket).await {
        Ok(mut c) => {
            c.call::<termaxal_core::protocol::ImportCommitResult>(
                method::IMPORT_COMMIT,
                &commit_params,
            )
            .await?
        }
        Err(_) => {
            let mut notes = Vec::new();
            let mut saved_vault = false;
            let mut saved_ssh = false;

            if commit_params.to_vault {
                let vm = termaxal_core::VaultManager::new_default();
                if vm.is_unlocked() {
                    let h_cnt = vm.add_hosts(commit_params.hosts.clone())?;
                    let p_cnt = vm.add_presets(commit_params.presets.clone())?;
                    notes.push(format!(
                        "Saved {h_cnt} hosts and {p_cnt} presets into local vault."
                    ));
                    saved_vault = true;
                } else {
                    notes.push("Vault is locked or uninitialized; run `termaxal vault unlock` or pass --to-ssh-config".into());
                }
            }

            if commit_params.to_ssh_config {
                termaxal_core::append_to_ssh_config(&commit_params.hosts)?;
                saved_ssh = true;
                notes.push(format!(
                    "Appended {} hosts to ~/.ssh/config.",
                    commit_params.hosts.len()
                ));
            }

            termaxal_core::protocol::ImportCommitResult {
                hosts_imported: commit_params.hosts.len(),
                presets_imported: commit_params.presets.len(),
                saved_to_vault: saved_vault,
                saved_to_ssh_config: saved_ssh,
                notes,
            }
        }
    };

    for note in res.notes {
        println!("{note}");
    }

    Ok(ExitCode::SUCCESS)
}

fn print_status(s: &DaemonStatus) {
    println!(
        "termaxald {} (pid {}) up {}s on {}",
        s.version, s.pid, s.uptime_secs, s.socket
    );
    println!("tunnels: {}", s.tunnels);
    if s.sessions.is_empty() {
        println!("sessions: none");
    }
    for x in &s.sessions {
        println!(
            "session {} {} channels={}",
            x.host,
            if x.connected { "connected" } else { "closed" },
            x.channels_opened
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remote_specs() {
        assert_eq!(parse_remote("5432").unwrap(), ("localhost".into(), 5432));
        assert_eq!(parse_remote("db:5432").unwrap(), ("db".into(), 5432));
        assert_eq!(parse_remote("[::1]:80").unwrap(), ("::1".into(), 80));
        assert!(parse_remote("db:0").is_err());
        assert!(parse_remote(":80").is_err());
    }

    #[test]
    fn exec_specs() {
        let t = |s| parse_exec_tunnel(s).unwrap();
        assert_eq!(t("gpu:8188"), ("gpu".into(), "localhost".into(), 8188));
        assert_eq!(t("me@gpu:db:5432"), ("me@gpu".into(), "db".into(), 5432));
        assert_eq!(t("gpu:[::1]:5432"), ("gpu".into(), "::1".into(), 5432));
        assert!(parse_exec_tunnel("gpu").is_err());
        assert!(parse_exec_tunnel(":80").is_err());
    }

    #[test]
    fn exec_specs_reject_empty_parts_and_bad_ports() {
        assert!(parse_exec_tunnel("gpu::80").is_err(), "empty remote host");
        assert!(parse_exec_tunnel("gpu:[]:80").is_err(), "empty v6 host");
        assert!(parse_exec_tunnel("gpu:db:0").is_err());
        assert!(parse_exec_tunnel("gpu:db:70000").is_err());
        assert!(parse_exec_tunnel("gpu:db:http").is_err());
    }

    #[test]
    fn port_parsing() {
        assert_eq!(parse_port("1").unwrap(), 1);
        assert_eq!(parse_port("65535").unwrap(), 65535);
        for bad in ["0", "65536", "", "-1", " 22", "22 ", "0x16", "http"] {
            let err = parse_port(bad).unwrap_err().to_string();
            assert_eq!(err, format!("invalid port '{bad}'"));
        }
    }

    #[test]
    fn remote_specs_edge_cases() {
        // Bare IPv6 without brackets: the last colon separates the port.
        assert_eq!(parse_remote("::1:22").unwrap(), ("::1".into(), 22));
        assert!(parse_remote("db:").is_err());
        assert!(parse_remote("[]:80").is_err());
        assert!(parse_remote("").is_err());
    }

    #[test]
    fn human_bytes_units() {
        assert_eq!(human_bytes(0), "0B");
        assert_eq!(human_bytes(1023), "1023B");
        assert_eq!(human_bytes(1024), "1.0K");
        assert_eq!(human_bytes(1536), "1.5K");
        assert_eq!(human_bytes(1024 * 1024), "1.0M");
        assert_eq!(human_bytes(5 * 1024 * 1024 * 1024), "5.0G");
        assert_eq!(human_bytes(1024u64.pow(4)), "1.0T");
        // Terabytes is the largest unit.
        assert_eq!(human_bytes(2048 * 1024u64.pow(4)), "2048.0T");
    }

    #[test]
    fn format_time_zero_is_placeholder() {
        assert_eq!(format_time(0), "-");
    }

    #[test]
    fn password_fallback_detection() {
        assert!(!rpc_allows_password(None));
        assert!(!rpc_allows_password(Some(&json!({}))));
        assert!(!rpc_allows_password(Some(&json!({"methods": "password"}))));
        assert!(!rpc_allows_password(Some(
            &json!({"methods": ["publickey"]})
        )));
        assert!(rpc_allows_password(Some(
            &json!({"methods": ["publickey", "password"]})
        )));
        assert!(rpc_allows_password(Some(
            &json!({"methods": ["Keyboard-Interactive"]})
        )));
        assert!(!rpc_allows_password(Some(&json!({"methods": [1, null]}))));
    }

    fn parse(args: &[&str]) -> Result<Cli, clap::Error> {
        Cli::try_parse_from(std::iter::once("termaxal").chain(args.iter().copied()))
    }

    #[test]
    fn cli_no_subcommand_means_default_tui() {
        assert!(parse(&[]).unwrap().cmd.is_none());
    }

    #[test]
    fn cli_global_flags_work_before_and_after_subcommand() {
        let c = parse(&["--json", "status"]).unwrap();
        assert!(c.json && matches!(c.cmd, Some(Cmd::Status)));
        let c = parse(&["status", "--json", "--socket", "/tmp/x.sock"]).unwrap();
        assert!(c.json);
        assert_eq!(c.socket, Some(PathBuf::from("/tmp/x.sock")));
    }

    #[test]
    fn cli_tunnel_up_parses_positionals_and_defaults() {
        let c = parse(&[
            "tunnel",
            "up",
            "me@gpu",
            "5432",
            "-p",
            "6000",
            "--strict-port",
        ])
        .unwrap();
        match c.cmd {
            Some(Cmd::Tunnel(TunnelCmd::Up {
                host,
                remote,
                local_port,
                strict_port,
                bind,
                ..
            })) => {
                assert_eq!(host, "me@gpu");
                assert_eq!(remote, "5432");
                assert_eq!(local_port, Some(6000));
                assert!(strict_port);
                assert_eq!(bind, "127.0.0.1");
            }
            _ => panic!("expected tunnel up"),
        }
    }

    #[test]
    fn cli_rejects_bad_input() {
        assert!(parse(&["bogus"]).is_err());
        assert!(parse(&["tunnel", "up", "host"]).is_err(), "missing remote");
        assert!(parse(&["tunnel", "up", "h", "1", "-p", "70000"]).is_err());
    }

    #[test]
    fn cli_exec_requires_tunnel_and_command() {
        assert!(parse(&["exec", "--", "ls"]).is_err(), "no --tunnel");
        assert!(parse(&["exec", "-t", "gpu:80"]).is_err(), "no command");
        let c = parse(&[
            "exec", "-t", "gpu:80", "-t", "db:5432", "--", "curl", "-s", "x",
        ])
        .unwrap();
        match c.cmd {
            Some(Cmd::Exec(a)) => {
                assert_eq!(a.tunnels, ["gpu:80", "db:5432"]);
                assert_eq!(a.command, ["curl", "-s", "x"]);
            }
            _ => panic!("expected exec"),
        }
    }

    #[test]
    fn cli_daemon_bridge_is_hidden_but_parses() {
        assert!(matches!(
            parse(&["daemon", "bridge"]).unwrap().cmd,
            Some(Cmd::Daemon(DaemonCmd::Bridge))
        ));
    }

    #[test]
    fn accept_new_deprecation_detected_only_before_double_dash() {
        let v = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert!(uses_deprecated_accept_new(&v(&[
            "termaxal",
            "sftp",
            "--accept-new",
            "h"
        ])));
        assert!(!uses_deprecated_accept_new(&v(&[
            "termaxal",
            "shell",
            "connect",
            "h",
            "--",
            "x",
            "--accept-new"
        ])));
        assert!(!uses_deprecated_accept_new(&v(&["termaxal", "ls"])));
    }

    #[test]
    fn confirm_host_key_refuses_non_interactive_stdin_with_guidance() {
        if std::io::stdin().is_terminal() {
            return; // would block on a real prompt
        }
        let d = serde_json::json!({"host":"h","port":22,"algorithm":"ssh-ed25519","fingerprint":"SHA256:x"});
        let msg = confirm_host_key(&d).unwrap_err().to_string();
        assert!(msg.contains("unknown host key for h:22"), "{msg}");
        assert!(msg.contains("ssh-keyscan"), "{msg}");
    }

    #[test]
    fn clap_command_definition_is_valid() {
        use clap::CommandFactory;
        Cli::command().debug_assert();
    }

    #[test]
    fn sftp_target_carries_host_trust_and_absolute_identity() {
        let hk = HostKeyArgs {
            accept_new: false,
            identity: Some(PathBuf::from("/abs/id_ed25519")),
        };
        let t = sftp_target("me@box", &hk, Some("SHA256:abc".into()));
        assert_eq!(t.host, "me@box");
        assert_eq!(t.identity.as_deref(), Some("/abs/id_ed25519"));
        assert_eq!(t.trust_host_key.as_deref(), Some("SHA256:abc"));
        assert!(t.key_passphrase.is_none());

        let none = HostKeyArgs {
            accept_new: true,
            identity: None,
        };
        let t = sftp_target("h", &none, None);
        assert!(t.identity.is_none() && t.trust_host_key.is_none());
    }

    #[test]
    fn abs_makes_relative_paths_absolute_and_keeps_absolute_ones() {
        assert!(Path::new(&abs(Path::new("rel/key"))).is_absolute());
        let a = if cfg!(windows) { r"C:\x\y" } else { "/x/y" };
        assert_eq!(abs(Path::new(a)), a);
    }

    #[test]
    fn format_time_is_days_and_clock_since_epoch() {
        assert_eq!(format_time(1), "+0d 00:00");
        assert_eq!(format_time(3600 + 120), "+0d 01:02");
        assert_eq!(
            format_time(86400 * 3 + 23 * 3600 + 59 * 60 + 59),
            "+3d 23:59"
        );
    }

    #[test]
    fn rpc_allows_password_detection() {
        use serde_json::json;
        assert!(!rpc_allows_password(None));
        assert!(!rpc_allows_password(Some(&json!({}))));
        assert!(!rpc_allows_password(Some(&json!({"methods": "password"}))));
        assert!(!rpc_allows_password(Some(
            &json!({"methods": ["publickey"]})
        )));
        assert!(rpc_allows_password(Some(
            &json!({"methods": ["publickey", "Password"]})
        )));
        assert!(rpc_allows_password(Some(
            &json!({"methods": ["keyboard-interactive"]})
        )));
        assert!(!rpc_allows_password(Some(&json!({"methods": [1, null]}))));
    }

    #[test]
    fn abs_makes_relative_paths_absolute() {
        let r = abs(Path::new("some/key"));
        assert!(Path::new(&r).is_absolute());
        assert!(r.ends_with("key"));
        let a = std::env::temp_dir();
        assert_eq!(abs(&a), a.display().to_string());
    }
}
