//! Runs the test SSH/SFTP server until killed.
//!
//!   termaxal-testsshd --root DIR [--authorized KEY.pub] [--port 2222]
//!       [--bind 127.0.0.1] [--allow-shell] [--allow-exec]
//!       [--host-key FILE] [--known-hosts FILE] [--max-read BYTES]
//!
//! `--host-key` keeps the server's identity across runs (created if missing);
//! `--known-hosts` appends the line a client needs to trust it. Prints
//! `listening on 127.0.0.1:PORT` once ready.
//!
//! Password authentication (for the one-time-password key-install flow) is
//! enabled by setting `TERMAXAL_TESTSSHD_PASSWORD` in the environment; it is
//! deliberately not a command-line argument, so it does not show in process
//! listings. With a password set, `--authorized` may be omitted: a key the
//! client installs into `<root>/.ssh/authorized_keys` is accepted from then
//! on. `--allow-shell` enables the interactive shell channel (each line runs
//! with `sh -c` in the root folder) and `--allow-exec` the `exec` channel;
//! both are off by default and only safe on a throwaway loopback server.

use std::io::Write;
use std::net::IpAddr;
use std::path::PathBuf;

use anyhow::{Context, bail};
use termaxal_testsshd::keys::PublicKey;
use termaxal_testsshd::{Options, load_or_create_key, start};

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let mut root = None;
    let mut authorized = vec![];
    let mut port = 0u16;
    let mut bind: IpAddr = "127.0.0.1".parse().unwrap();
    let mut allow_shell = false;
    let mut allow_exec = false;
    let mut host_key = None;
    let mut known_hosts = None;
    let mut max_read = Some(32 * 1024);
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        let mut val = || args.next().with_context(|| format!("{a} needs a value"));
        match a.as_str() {
            "--root" => root = Some(PathBuf::from(val()?)),
            "--authorized" => {
                let p = val()?;
                authorized.push(
                    PublicKey::read_openssh_file(std::path::Path::new(&p))
                        .with_context(|| format!("reading {p}"))?,
                );
            }
            "--port" => port = val()?.parse()?,
            "--bind" => bind = val()?.parse().context("--bind needs an IP address")?,
            "--allow-shell" => allow_shell = true,
            "--allow-exec" => allow_exec = true,
            "--host-key" => host_key = Some(PathBuf::from(val()?)),
            "--known-hosts" => known_hosts = Some(PathBuf::from(val()?)),
            "--max-read" => max_read = Some(val()?.parse()?).filter(|n| *n > 0),
            "-h" | "--help" => {
                println!(
                    "{}",
                    include_str!("main.rs")
                        .lines()
                        .take_while(|l| l.starts_with("//!"))
                        .map(|l| l.trim_start_matches("//!"))
                        .collect::<Vec<_>>()
                        .join("\n")
                );
                return Ok(());
            }
            other => bail!("unknown argument {other}"),
        }
    }
    let root = root.context("--root is required")?;
    let password = std::env::var("TERMAXAL_TESTSSHD_PASSWORD")
        .ok()
        .filter(|p| !p.is_empty());
    if authorized.is_empty() && password.is_none() {
        bail!(
            "--authorized is required (or set TERMAXAL_TESTSSHD_PASSWORD \
             for password authentication)"
        );
    }
    let mut opts = Options::new(root, authorized);
    opts.bind = std::net::SocketAddr::new(bind, port);
    opts.password = password;
    opts.allow_shell = allow_shell;
    opts.allow_exec = allow_exec;
    opts.max_read = max_read;
    if let Some(p) = host_key {
        opts.host_key = Some(load_or_create_key(&p)?);
    }
    let server = start(opts).await?;
    if let Some(p) = known_hosts {
        let mut f = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&p)?;
        writeln!(f, "{}", server.known_hosts_line())?;
    }
    println!("listening on {}", server.addr);
    std::future::pending::<()>().await;
    Ok(())
}
