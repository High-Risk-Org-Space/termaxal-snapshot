// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

//! Self-updater and private distribution server for Termaxal across Tailscale / LAN.
//!
//! Trust model (see [`manifest`]): every release ships a manifest signed with
//! an offline Ed25519 key; this binary only installs artifacts listed in a
//! manifest that verifies against its compiled-in keys, matches the running
//! platform, hashes correctly, and is not older than what is installed.

pub mod install;
pub mod manifest;
pub mod release;

use std::cmp::Ordering;
use std::fs::{self, File};
use std::io::Write;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, anyhow, bail};
use clap::Args;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

use install::Install;
use manifest::{Artifact, Manifest, SignedManifest};

const DEFAULT_SERVER_PORT: u16 = 8443;
const CURRENT_VERSION: &str = env!("CARGO_PKG_VERSION");
const SIGNATURE_COLOR: &str = "#99aebb";
const GITHUB_REPO: &str = "High-Risk-Org-Space/termaxal";

/// Commit count this binary was built from (0 for builds outside git).
fn current_build() -> u64 {
    env!("TERMAXAL_BUILD_NUM").parse().unwrap_or(0)
}

#[derive(Args, Debug, Clone)]
pub struct UpdateArgs {
    /// Preferred update server URL (e.g. https://host.tailnet.ts.net:8444). Tried first; others are discovered automatically.
    #[arg(long, env = "TERMAXAL_UPDATE_URL")]
    pub server: Option<String>,

    /// Only check for updates without applying.
    #[arg(long)]
    pub check: bool,

    /// Force re-installation even if already up to date.
    #[arg(short, long)]
    pub force: bool,

    /// Target channel (default: prerelease).
    #[arg(long, default_value = "prerelease")]
    pub channel: String,

    /// Bearer token for a release server started with --token.
    #[arg(long, env = "TERMAXAL_RELEASE_TOKEN", hide_env_values = true)]
    pub token: Option<String>,

    /// Skip the Tailnet server and use the private GitHub release (needs `gh auth login`).
    #[arg(long)]
    pub github: bool,

    // --- post-exit helper used by the Windows GUI ("restart to update") ---
    /// Staged, already-verified bundle directory to move into --install-dir.
    #[arg(long, hide = true, requires = "install_dir")]
    pub apply_staged: Option<PathBuf>,
    #[arg(long, hide = true)]
    pub install_dir: Option<PathBuf>,
    /// Wait for this process (the GUI) to exit before swapping files.
    #[arg(long, hide = true)]
    pub wait_pid: Option<u32>,
    /// Executable (file name inside --install-dir) to start afterwards.
    #[arg(long, hide = true)]
    pub relaunch: Option<String>,
}

#[derive(Args, Debug, Clone)]
pub struct ServeArgs {
    /// Bind address (defaults to auto-detected Tailnet IP or 127.0.0.1. NEVER binds to 0.0.0.0).
    #[arg(long)]
    pub bind: Option<String>,

    /// Port to listen on (default: 8443).
    #[arg(short, long, default_value_t = DEFAULT_SERVER_PORT)]
    pub port: u16,

    /// Directory containing release artifacts (default: dist).
    #[arg(long, default_value = "dist")]
    pub dist: PathBuf,

    /// Optional bearer auth token. If omitted, accessible to any node on the Tailnet/LAN.
    #[arg(long, env = "TERMAXAL_RELEASE_TOKEN")]
    pub token: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ArtifactInfo {
    pub name: String,
    pub kind: String,
    pub size: u64,
    pub size_human: String,
    pub sha256: String,
    pub url: String,
}

/// `/api/latest` response. `version`/`artifacts` are the legacy (unsigned)
/// listing kept for pre-0.1.11 clients; current clients use only
/// `signed_manifest`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReleaseManifest {
    pub version: String,
    pub channel: String,
    pub artifacts: Vec<ArtifactInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub signed_manifest: Option<SignedManifest>,
}

// ---------------------------------------------------------------------------
// HTTP(S) client (ureq + rustls, Mozilla roots)
// ---------------------------------------------------------------------------
// The Tailnet release server sits behind `tailscale serve` (HTTPS with a
// ts.net certificate). Integrity never depends on TLS — the manifest is
// signed — but TLS stays verified so a release token is never sent to an
// impostor. Blocking ureq calls run on tokio's blocking pool.

fn agent(timeout_global: Option<Duration>) -> ureq::Agent {
    ureq::Agent::config_builder()
        .timeout_connect(Some(Duration::from_secs(5)))
        .timeout_global(timeout_global)
        .http_status_as_error(false)
        .user_agent(format!("termaxal-updater/{CURRENT_VERSION}"))
        .build()
        .into()
}

fn with_token<B>(req: ureq::RequestBuilder<B>, token: Option<&str>) -> ureq::RequestBuilder<B> {
    match token {
        Some(t) if !t.is_empty() => req.header("Authorization", format!("Bearer {t}")),
        _ => req,
    }
}

/// GET returning (status, body); bodies are capped at 16 MiB.
async fn http_get(url_str: &str, token: Option<&str>) -> Result<(u16, Vec<u8>)> {
    let (url, token) = (url_str.to_string(), token.map(str::to_string));
    tokio::task::spawn_blocking(move || -> Result<(u16, Vec<u8>)> {
        let mut res = with_token(
            agent(Some(Duration::from_secs(15))).get(&url),
            token.as_deref(),
        )
        .call()
        .with_context(|| format!("cannot reach {url}"))?;
        let status = res.status().as_u16();
        let body = res
            .body_mut()
            .with_config()
            .limit(16 << 20)
            .read_to_vec()
            .with_context(|| format!("reading {url}"))?;
        Ok((status, body))
    })
    .await?
}

/// Streams `url_str` into `dest`, resuming from an existing partial download
/// checkpoint when `expected_sha256` matches its `.sha256` sidecar and the server
/// supports HTTP `Range`. Stops reading past `max_len` (the signed size) so a
/// hostile server cannot fill the disk. Preserves the partial file on network
/// errors so the next run can resume.
async fn http_download_to_file(
    url_str: &str,
    token: Option<&str>,
    dest: &Path,
    max_len: u64,
    expected_sha256: &str,
) -> Result<()> {
    let (url, token, dest, expected_sha) = (
        url_str.to_string(),
        token.map(str::to_string),
        dest.to_path_buf(),
        expected_sha256.to_string(),
    );
    tokio::task::spawn_blocking(move || -> Result<()> {
        use std::io::{Read, Seek, SeekFrom};

        let ckpt_path = dest.with_extension("ckpt");
        let ckpt_matches = fs::read_to_string(&ckpt_path)
            .map(|s| s.trim().eq_ignore_ascii_case(&expected_sha))
            .unwrap_or(false);

        let mut offset = if ckpt_matches && dest.is_file() {
            let len = fs::metadata(&dest).map(|m| m.len()).unwrap_or(0);
            if len > max_len {
                let _ = fs::remove_file(&dest);
                0
            } else {
                len
            }
        } else {
            let _ = fs::remove_file(&dest);
            0
        };

        let _ = fs::write(&ckpt_path, &expected_sha);

        if offset == max_len && max_len > 0 {
            println!(
                "Found complete cached download ({:.1} MB), verifying...",
                offset as f64 / (1024.0 * 1024.0)
            );
            return Ok(());
        }

        let mut req = with_token(agent(None).get(&url), token.as_deref());
        if offset > 0 {
            req = req.header("Range", &format!("bytes={offset}-"));
        }
        let mut res = req.call().with_context(|| format!("cannot reach {url}"))?;
        let status = res.status().as_u16();
        let mut file = if status == 206 && offset > 0 {
            println!(
                "Resuming download from {:.1} / {:.1} MB...",
                offset as f64 / (1024.0 * 1024.0),
                max_len as f64 / (1024.0 * 1024.0)
            );
            let mut f = fs::OpenOptions::new()
                .write(true)
                .open(&dest)
                .context("Failed to open partial download file for resume")?;
            f.seek(SeekFrom::End(0))?;
            f
        } else if status == 200 {
            offset = 0;
            File::create(&dest).context("Failed to create temporary download file")?
        } else {
            bail!("Server returned HTTP {}", status);
        };

        let remaining_limit = max_len.saturating_sub(offset) + 1;
        let mut reader = res.body_mut().as_reader().take(remaining_limit);
        let mut chunk = vec![0u8; 1 << 16];
        let mut downloaded = offset;
        loop {
            let n = reader.read(&mut chunk)?;
            if n == 0 {
                break;
            }
            file.write_all(&chunk[..n])?;
            downloaded += n as u64;
            print!(
                "\rDownloading... {:.1} MB",
                downloaded as f64 / (1024.0 * 1024.0)
            );
            let _ = std::io::stdout().flush();
        }
        println!();
        file.flush()?;
        Ok(())
    })
    .await?
}

/// Size + SHA-256 check of a downloaded file against its signed manifest entry.
fn verify_download(path: &Path, art: &Artifact) -> Result<()> {
    use std::io::Read;
    let len = fs::metadata(path)?.len();
    if len != art.size {
        bail!(
            "size mismatch for {}: expected {} bytes, got {len}",
            art.name,
            art.size
        );
    }
    let mut f = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 1 << 16];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let actual_sha = format!("{:x}", hasher.finalize());
    if !actual_sha.eq_ignore_ascii_case(&art.sha256) {
        bail!(
            "SHA256 verification failed!\nExpected: {}\nActual:   {}",
            art.sha256,
            actual_sha
        );
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Server Discovery Logic
// ---------------------------------------------------------------------------

/// Release servers to try, in order: --server / TERMAXAL_UPDATE_URL, the last
/// server that worked, the Tailnet host (MagicDNS, HTTPS via `tailscale serve`),
/// this machine's Tailscale addresses, then localhost. Discovery is part of
/// every update check, so an unreachable configured server is never fatal.
fn candidate_servers(provided: Option<String>) -> Vec<String> {
    let mut c: Vec<String> = Vec::new();
    let mut push = |u: String| {
        let u = u.trim().trim_end_matches('/').to_string();
        if !u.is_empty() && !c.contains(&u) {
            c.push(u);
        }
    };
    if let Some(s) = provided {
        push(s);
    }
    if let Ok(cached) = fs::read_to_string(cache_path()) {
        push(cached);
    }
    for host in ["auto-ubuntu-server.tail718860.ts.net", "termaxal-dist"] {
        push(format!("https://{host}:8444"));
        push(format!("https://{host}:{DEFAULT_SERVER_PORT}"));
    }
    for iface in termaxal_core::probe::detect_interfaces() {
        if iface.kind == "tailscale" {
            for ip in iface.ips {
                push(format!("http://{ip}:{DEFAULT_SERVER_PORT}"));
            }
        }
    }
    push(format!("http://127.0.0.1:{DEFAULT_SERVER_PORT}"));
    push("http://127.0.0.1:8001".to_string());
    c
}

fn cache_path() -> PathBuf {
    termaxal_core::paths::config_dir().join("update_server.txt")
}

fn remember_server(url: &str) {
    let p = cache_path();
    if let Some(dir) = p.parent() {
        let _ = fs::create_dir_all(dir);
    }
    let _ = fs::write(p, url);
}

/// The signed manifest a server offers: inline in /api/latest, or — for a
/// release server predating signed updates — the raw dist/ files.
async fn server_signed_manifest(url: &str, token: Option<&str>) -> Result<SignedManifest> {
    let (code, body) = http_get(&format!("{url}/api/latest"), token).await?;
    match code {
        200 => {}
        401 => bail!("{url} requires a token: pass --token or set TERMAXAL_RELEASE_TOKEN"),
        c => bail!("{url} returned HTTP {c}"),
    }
    let v: serde_json::Value =
        serde_json::from_slice(&body).context("not a Termaxal release server")?;
    if let Some(sm) = v.get("signed_manifest").filter(|s| !s.is_null()) {
        return Ok(serde_json::from_value(sm.clone())?);
    }
    let (c1, payload) = http_get(&format!("{url}/download/manifest.json"), token).await?;
    let (c2, sig) = http_get(&format!("{url}/download/manifest.sig"), token).await?;
    if c1 != 200 || c2 != 200 {
        bail!("{url} has no signed release published yet");
    }
    let sig: serde_json::Value = serde_json::from_slice(&sig)?;
    Ok(SignedManifest {
        payload: <base64ct::Base64 as base64ct::Encoding>::encode_string(&payload),
        key_id: sig["key_id"].as_str().unwrap_or_default().to_string(),
        signature: sig["signature"].as_str().unwrap_or_default().to_string(),
    })
}

// ---------------------------------------------------------------------------
// GitHub (private repo via the user's authenticated `gh`) fallback
// ---------------------------------------------------------------------------

fn gh(args: &[&str]) -> Result<std::process::Output> {
    let out = termaxal_core::proc::std_command("gh")
        .args(args)
        .output()
        .context("`gh` (GitHub CLI) is not installed")?;
    if !out.status.success() {
        bail!(
            "gh {}: {}",
            args.join(" "),
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    Ok(out)
}

/// Newest release tag that carries a signed manifest.
fn github_signed_manifest() -> Result<(String, SignedManifest)> {
    let out = gh(&[
        "release",
        "list",
        "--json",
        "tagName",
        "--limit",
        "30",
        "-R",
        GITHUB_REPO,
    ])?;
    let list: Vec<serde_json::Value> = serde_json::from_slice(&out.stdout)?;
    let mut tags: Vec<String> = list
        .iter()
        .filter_map(|r| r.get("tagName")?.as_str().map(str::to_string))
        .collect();
    tags.sort_by(|a, b| manifest::cmp_semver(b, a));
    let dir = tempdir_in_cache()?;
    for tag in tags.iter().take(5) {
        let ok = gh(&[
            "release",
            "download",
            tag,
            "-p",
            "manifest.json",
            "-p",
            "manifest.sig",
            "-D",
            &dir.to_string_lossy(),
            "--clobber",
            "-R",
            GITHUB_REPO,
        ]);
        if ok.is_ok()
            && let Some(sm) = release::read_signed(&dir)
        {
            let _ = fs::remove_dir_all(&dir);
            return Ok((tag.clone(), sm));
        }
    }
    let _ = fs::remove_dir_all(&dir);
    bail!("no GitHub release of {GITHUB_REPO} carries a signed manifest yet")
}

fn tempdir_in_cache() -> Result<PathBuf> {
    let d = std::env::temp_dir().join(format!("termaxal-update-{}", std::process::id()));
    fs::create_dir_all(&d)?;
    Ok(d)
}

// ---------------------------------------------------------------------------
// SemVer Comparison Logic
// ---------------------------------------------------------------------------

#[cfg(test)]
pub fn is_newer_semver(latest: &str, current: &str) -> bool {
    manifest::cmp_semver(latest, current) == Ordering::Greater
}

// ---------------------------------------------------------------------------
// Subcommand Implementation: `termaxal update`
// ---------------------------------------------------------------------------

enum Source {
    Server(String),
    GitHub(String),
}

async fn fetch_signed(args: &UpdateArgs, token: Option<&str>) -> Result<(Source, SignedManifest)> {
    let server_err = if args.github {
        anyhow!("--github")
    } else {
        let mut errs = Vec::new();
        let mut found = None;
        for url in candidate_servers(args.server.clone()) {
            match server_signed_manifest(&url, token).await {
                Ok(sm) => {
                    found = Some((url, sm));
                    break;
                }
                Err(e) => errs.push(format!("{e:#}")),
            }
        }
        match found {
            Some((url, sm)) => {
                println!("Host endpoint:   \x1b[36m{}\x1b[0m", url);
                remember_server(&url);
                return Ok((Source::Server(url), sm));
            }
            None => anyhow!(
                "no release server with a signed release found:\n  {}",
                errs.join("\n  ")
            ),
        }
    };
    match github_signed_manifest() {
        Ok((tag, sm)) => {
            println!("Host endpoint:   \x1b[36mGitHub {GITHUB_REPO} {tag}\x1b[0m (via gh)");
            Ok((Source::GitHub(tag), sm))
        }
        Err(gh_err) => {
            if !args.github {
                eprintln!("\x1b[31;1m✕ Cannot get a signed release manifest\x1b[0m");
                eprintln!("Tailnet server: {server_err}");
                eprintln!("GitHub:         {gh_err}\n");
                eprintln!("\x1b[1mTroubleshooting Directions:\x1b[0m");
                eprintln!(
                    "1. Verify the release server is running on the host: `termaxal serve --port 8443`"
                );
                eprintln!(
                    "2. Confirm Tailscale connectivity between your devices: `tailscale status`"
                );
                eprintln!(
                    "3. Try specifying the host directly: `termaxal update --server https://<host>.<tailnet>.ts.net:8444`"
                );
                eprintln!("4. Or use GitHub: `gh auth login`, then `termaxal update --github`");
            }
            bail!("Update host connection failed: {server_err}; GitHub: {gh_err}")
        }
    }
}

pub async fn run_update(args: UpdateArgs) -> Result<()> {
    if let Some(staged) = &args.apply_staged {
        let res = install::apply_staged(install::StagedApply {
            staged,
            install_dir: args.install_dir.as_deref().unwrap(),
            wait_pid: args.wait_pid,
            relaunch: args.relaunch.as_deref(),
        });
        if let Err(e) = &res {
            install::tracing_log(&format!("apply-staged FAILED: {e:#}"));
        }
        return res;
    }

    println!(
        "\x1b[38;2;153;174;187mTermaxal Self-Updater\x1b[0m (signed releases via Tailnet or private GitHub)"
    );
    let token = args.token.clone().filter(|t| !t.is_empty());
    let start_time = std::time::Instant::now();
    let (source, signed) = fetch_signed(&args, token.as_deref()).await?;
    let latency = start_time.elapsed().as_millis();

    let m: Manifest = signed.verify()?;
    println!(
        "\x1b[32;1m✓ Release manifest signature verified\x1b[0m (key {}, {}ms)",
        signed.key_id, latency
    );

    let inst = install::detect()?;
    install::cleanup_old(inst.path());
    let (os, arch) = (std::env::consts::OS, std::env::consts::ARCH);
    let cur_build = current_build();
    println!(
        "Local version:   \x1b[1mv{}+{}\x1b[0m ({os}/{arch}, {})",
        CURRENT_VERSION,
        cur_build,
        inst.kind()
    );
    println!(
        "Remote version:  \x1b[1mv{}+{}\x1b[0m ({}, {})",
        m.version, m.build, m.channel, m.commit
    );

    let order = manifest::compare_release(&m.version, m.build, CURRENT_VERSION, cur_build);
    let artifact = m.find(os, arch, inst.kind());

    if args.check {
        match (order, artifact) {
            (Ordering::Greater, Some(a)) => {
                println!(
                    "\x1b[33;1m✓ Update available: v{}+{} -> v{}+{}\x1b[0m ({})",
                    CURRENT_VERSION, cur_build, m.version, m.build, a.name
                );
                println!("Run `termaxal update` to download and apply.");
            }
            (Ordering::Greater, None) => {
                println!(
                    "Newer release v{} has no {os}/{arch} {} artifact.",
                    m.version,
                    inst.kind()
                );
            }
            _ => println!(
                "\x1b[32;1m✓ Update channel is working properly.\x1b[0m You are currently running the latest version."
            ),
        }
        return Ok(());
    }

    match order {
        Ordering::Less => {
            // Anti-rollback: a validly signed *old* manifest must never downgrade.
            println!("Remote release is older than this build; refusing to downgrade.");
            return Ok(());
        }
        Ordering::Equal if !args.force => {
            println!("✓ Termaxal is already up to date. (Use --force to reinstall)");
            return Ok(());
        }
        _ => {}
    }

    let target = match &inst {
        Install::GuiBundled(p) => bail!(
            "{} ships inside the Termaxal GUI bundle; update from the app (Settings → Update) so GUI and CLI stay in step",
            p.display()
        ),
        other => other.path().to_path_buf(),
    };
    let artifact = artifact.ok_or_else(|| {
        anyhow!(
            "release v{} has no {os}/{arch} {} artifact",
            m.version,
            inst.kind()
        )
    })?;

    println!(
        "Downloading \x1b[1m{}\x1b[0m ({:.1} MB)...",
        artifact.name,
        artifact.size as f64 / (1024.0 * 1024.0)
    );
    let tmp = target.with_file_name(format!(".{}.part", artifact.name));
    let ckpt = tmp.with_extension("ckpt");
    let already_verified = tmp.is_file() && verify_download(&tmp, artifact).is_ok();
    if already_verified {
        println!("\x1b[32;1m✓ Resumed from verified full download checkpoint\x1b[0m");
    } else {
        match &source {
            Source::Server(url) => {
                http_download_to_file(
                    &format!("{url}/download/{}", artifact.name),
                    token.as_deref(),
                    &tmp,
                    artifact.size,
                    &artifact.sha256,
                )
                .await?;
            }
            Source::GitHub(tag) => {
                gh(&[
                    "release",
                    "download",
                    tag,
                    "-p",
                    &artifact.name,
                    "-O",
                    &tmp.to_string_lossy(),
                    "--clobber",
                    "-R",
                    GITHUB_REPO,
                ])?;
            }
        }
        if let Err(e) = verify_download(&tmp, artifact) {
            let _ = fs::remove_file(&tmp);
            let _ = fs::remove_file(&ckpt);
            return Err(e);
        }
        println!("\x1b[32;1m✓ SHA-256 and size match the signed manifest\x1b[0m");
    }
    let _ = fs::remove_file(&ckpt);
    install::replace_file(&tmp, &target)?;

    println!(
        "\x1b[32;1m✓ Successfully updated Termaxal to v{}+{}!\x1b[0m",
        m.version, m.build
    );
    println!("Installed at: {}", target.display());
    println!(
        "Running instances keep the old version until restarted (daemon: `termaxal daemon stop && termaxal daemon start`)."
    );

    Ok(())
}

// ---------------------------------------------------------------------------
// Subcommand Implementation: `termaxal serve`
// ---------------------------------------------------------------------------

fn resolve_bind_ip(bind_opt: Option<&str>) -> Result<String> {
    if let Some(b) = bind_opt {
        let b = b.trim();
        if b == "0.0.0.0" || b == "::" || b == "[::]" {
            bail!(
                "Security violation: Binding to 0.0.0.0 is prohibited. Specify your Tailnet IP (100.x.y.z) or 127.0.0.1."
            );
        }
        return Ok(b.to_string());
    }

    // Auto-detect Tailscale IP (100.64.0.0/10)
    let ifaces = termaxal_core::probe::detect_interfaces();
    for iface in ifaces {
        if iface.kind == "tailscale" {
            for ip in iface.ips {
                if let Ok(addr) = ip.parse::<std::net::IpAddr>()
                    && let std::net::IpAddr::V4(v4) = addr
                {
                    let oct = v4.octets();
                    if oct[0] == 100 && (64..=127).contains(&oct[1]) {
                        return Ok(v4.to_string());
                    }
                }
            }
        }
    }

    // Default to loopback only
    Ok("127.0.0.1".into())
}

pub async fn run_serve(args: ServeArgs) -> Result<()> {
    let bind_ip = resolve_bind_ip(args.bind.as_deref())?;
    let bind_addr: SocketAddr = format!("{}:{}", bind_ip, args.port)
        .parse()
        .context("Invalid bind address or port")?;

    let listener = TcpListener::bind(bind_addr)
        .await
        .context(format!("Failed to bind to {}", bind_addr))?;

    let dist_dir = Arc::new(if args.dist.is_absolute() {
        args.dist
    } else {
        std::env::current_dir()?.join(args.dist)
    });

    println!("\x1b[38;2;153;174;187m=== Termaxal Private Tailscale Release Server ===\x1b[0m");
    println!("Listening on: \x1b[36;1mhttp://{}\x1b[0m", bind_addr);
    println!(
        "Serving artifacts from: \x1b[1m{}\x1b[0m",
        dist_dir.display()
    );
    println!("Accessible instantly to any machine possessing the binary on your Tailnet.");
    println!("Press Ctrl+C to terminate.\n");

    let token = Arc::new(args.token);

    loop {
        let (mut socket, peer_addr) = listener.accept().await?;
        let dist = dist_dir.clone();
        let tok = token.clone();

        tokio::spawn(async move {
            let mut req_buf = [0u8; 4096];
            let n = match socket.read(&mut req_buf).await {
                Ok(n) if n > 0 => n,
                _ => return,
            };

            let req_str = String::from_utf8_lossy(&req_buf[..n]);
            let first_line = req_str.lines().next().unwrap_or_default();
            let mut parts = first_line.split_whitespace();
            let method = parts.next().unwrap_or_default();
            let raw_path = parts.next().unwrap_or("/");

            // Parse path and query
            let (path, _query) = match raw_path.find('?') {
                Some(idx) => (&raw_path[..idx], &raw_path[idx + 1..]),
                None => (raw_path, ""),
            };

            // Basic token check if token is configured
            if let Some(expected_token) = tok.as_ref() {
                let authorized = req_str
                    .contains(&format!("Authorization: Bearer {}", expected_token))
                    || req_str.contains(&format!("token={}", expected_token));
                if !authorized {
                    let resp =
                        "HTTP/1.1 401 Unauthorized\r\nContent-Type: text/plain\r\n\r\nUnauthorized";
                    let _ = socket.write_all(resp.as_bytes()).await;
                    return;
                }
            }

            if method != "GET" {
                let resp = "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\n\r\n";
                let _ = socket.write_all(resp.as_bytes()).await;
                return;
            }

            if path == "/api/latest" {
                let manifest = generate_manifest(&dist);
                let json = serde_json::to_vec_pretty(&manifest).unwrap_or_default();
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    json.len()
                );
                let _ = socket.write_all(resp.as_bytes()).await;
                let _ = socket.write_all(&json).await;
                return;
            }

            if path.starts_with("/download/") {
                let filename = path.trim_start_matches("/download/");
                // Bare file names only: no `../` escapes out of dist/.
                if !manifest::is_safe_name(filename) {
                    let resp = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n";
                    let _ = socket.write_all(resp.as_bytes()).await;
                    return;
                }
                let file_path = dist.join(filename);
                if file_path.is_file()
                    && let Ok(mut f) = tokio::fs::File::open(&file_path).await
                {
                    use tokio::io::AsyncSeekExt;
                    let meta = f.metadata().await.ok();
                    let len = meta.map(|m| m.len()).unwrap_or(0);
                    let mut start = 0u64;
                    let mut end = len.saturating_sub(1);
                    let mut is_partial = false;
                    if let Some(range_line) = req_str
                        .lines()
                        .find(|l| l.to_ascii_lowercase().starts_with("range:"))
                    {
                        let val = range_line.split_once(':').map(|x| x.1.trim()).unwrap_or("");
                        if let Some(spec) = val.strip_prefix("bytes=")
                            && let Some((s_str, e_str)) = spec.split_once('-')
                            && let Ok(s) = s_str.trim().parse::<u64>()
                        {
                            let e = e_str.trim().parse::<u64>().unwrap_or(len.saturating_sub(1));
                            if s < len && s <= e {
                                start = s;
                                end = e.min(len - 1);
                                is_partial = true;
                            } else {
                                let resp = format!(
                                    "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{len}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                                );
                                let _ = socket.write_all(resp.as_bytes()).await;
                                return;
                            }
                        }
                    }
                    let content_len = if len == 0 { 0 } else { end - start + 1 };
                    let header = if is_partial {
                        format!(
                            "HTTP/1.1 206 Partial Content\r\nAccept-Ranges: bytes\r\nContent-Range: bytes {}-{}/{}\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"{}\"\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            start, end, len, filename, content_len
                        )
                    } else {
                        format!(
                            "HTTP/1.1 200 OK\r\nAccept-Ranges: bytes\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"{}\"\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            filename, content_len
                        )
                    };
                    let _ = socket.write_all(header.as_bytes()).await;
                    if start > 0 {
                        let _ = f.seek(std::io::SeekFrom::Start(start)).await;
                    }
                    let mut remaining = content_len;
                    let mut buf = [0u8; 16384];
                    while remaining > 0 {
                        let to_read = (remaining as usize).min(buf.len());
                        match f.read(&mut buf[..to_read]).await {
                            Ok(0) | Err(_) => break,
                            Ok(read_bytes) => {
                                if socket.write_all(&buf[..read_bytes]).await.is_err() {
                                    break;
                                }
                                remaining -= read_bytes as u64;
                            }
                        }
                    }
                    return;
                }
                let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 14\r\n\r\nFile Not Found";
                let _ = socket.write_all(resp.as_bytes()).await;
                return;
            }

            // HTML Dashboard
            let manifest = generate_manifest(&dist);
            let mut items_html = String::new();
            for a in &manifest.artifacts {
                items_html.push_str(&format!(
                    r#"<li style="display:flex;justify-content:space-between;align-items:center;padding:12px;margin:8px 0;background:#0d1117;border:1px solid #30363d;border-radius:6px;">
                        <div>
                            <span style="font-family:monospace;font-weight:600;color:{};">{}</span>
                            <div style="font-size:0.8rem;color:#8b949e;font-family:monospace;">{} • SHA256: {}...</div>
                        </div>
                        <a href="{}" style="background:{};color:#000;font-weight:600;padding:6px 14px;border-radius:4px;text-decoration:none;">Download</a>
                    </li>"#,
                    SIGNATURE_COLOR, a.name, a.size_human, &a.sha256[..16.min(a.sha256.len())], a.url, SIGNATURE_COLOR
                ));
            }

            let html = format!(
                r#"<!DOCTYPE html>
<html>
<head>
    <meta charset="utf-8">
    <title>Termaxal — Tailnet Distribution</title>
</head>
<body style="background:#0b0e14;color:#c9d1d9;font-family:-apple-system,sans-serif;margin:40px auto;max-width:720px;padding:0 20px;">
    <div style="border-bottom:1px solid #30363d;padding-bottom:16px;margin-bottom:24px;display:flex;align-items:center;gap:12px;">
        <h1 style="margin:0;color:#fff;">Termaxal</h1>
        <span style="background:{};color:#000;font-weight:700;font-size:0.75rem;padding:2px 8px;border-radius:12px;">v{}</span>
        <span style="background:#21262d;color:#8b949e;font-size:0.75rem;padding:2px 8px;border-radius:12px;">Tailnet Release</span>
    </div>
    <p style="color:#8b949e;font-size:0.9rem;">Instant update portal for nodes across your Tailscale network. All binaries are SHA256 checksummed.</p>
    <ul style="list-style:none;padding:0;">{}</ul>
    <div style="margin-top:32px;padding:16px;background:#161b22;border:1px solid #30363d;border-radius:6px;font-size:0.85rem;color:#8b949e;">
        <strong>Quick CLI Update:</strong><br>
        <code>termaxal update --server http://{}:{}</code>
    </div>
</body>
</html>"#,
                SIGNATURE_COLOR,
                manifest.version,
                items_html,
                peer_addr.ip(),
                args.port
            );

            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                html.len(),
                html
            );
            let _ = socket.write_all(resp.as_bytes()).await;
        });
    }
}

fn generate_manifest(dist: &Path) -> ReleaseManifest {
    let mut artifacts = Vec::new();

    if dist.is_dir()
        && let Ok(entries) = fs::read_dir(dist)
    {
        for entry in entries.flatten() {
            let path = entry.path();
            let name = entry.file_name().to_string_lossy().to_string();

            if name.starts_with('.')
                || name.ends_with(".sha256")
                || name.ends_with(".sig")
                || name == "SHA256SUMS"
                || name == "manifest.json"
            {
                continue;
            }

            if path.is_file() {
                let size = path.metadata().map(|m| m.len()).unwrap_or(0);
                let mut sha = String::new();

                // Check if companion .sha256 file exists
                let companion = dist.join(format!("{}.sha256", name));
                if let Ok(content) = fs::read_to_string(&companion) {
                    sha = content
                        .split_whitespace()
                        .next()
                        .unwrap_or_default()
                        .to_string();
                }

                if sha.is_empty()
                    && let Ok(bytes) = fs::read(&path)
                {
                    sha = format!("{:x}", Sha256::digest(&bytes));
                }

                let kind = if name.ends_with(".AppImage") {
                    "appimage"
                } else if name.ends_with(".apk") {
                    "android-apk"
                } else if name.ends_with(".tar.gz") {
                    "cli-archive"
                } else {
                    "cli-binary"
                };

                artifacts.push(ArtifactInfo {
                    name: name.clone(),
                    kind: kind.to_string(),
                    size,
                    size_human: format!("{:.1} MB", size as f64 / (1024.0 * 1024.0)),
                    sha256: sha,
                    url: format!("/download/{}", name),
                });
            }
        }
    }

    artifacts.sort_by(|a, b| a.name.cmp(&b.name));

    // The signed manifest (scripts/sign_dist.sh) is authoritative for the version.
    let signed_manifest = release::read_signed(dist);
    let version = signed_manifest
        .as_ref()
        .and_then(|s| s.verify().ok())
        .map(|m| m.version)
        .unwrap_or_else(|| CURRENT_VERSION.to_string());

    ReleaseManifest {
        version,
        channel: "prerelease".to_string(),
        artifacts,
        signed_manifest,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_is_newer_semver() {
        assert!(is_newer_semver("0.1.1", "0.1.0"));
        assert!(is_newer_semver("0.2.0", "0.1.9"));
        assert!(is_newer_semver("1.0.0", "0.9.9"));
        assert!(is_newer_semver("v0.1.1", "0.1.0"));
        assert!(is_newer_semver("0.1.0", "0.1.0-pre6"));
        assert!(is_newer_semver("0.1.0-pre7", "0.1.0-pre6"));

        // Not newer
        assert!(!is_newer_semver("0.1.0", "0.1.0"));
        assert!(!is_newer_semver("0.1.0", "0.1.1"));
        assert!(!is_newer_semver("0.1.0-pre6", "0.1.0"));
        assert!(!is_newer_semver("0.1.0-pre6", "0.1.0-pre6"));
        assert!(!is_newer_semver("v0.1.0", "0.1.0"));
    }

    #[test]
    fn resolve_bind_ip_rejects_wildcards_and_passes_explicit() {
        for bad in ["0.0.0.0", "::", "[::]", "  0.0.0.0  "] {
            assert!(
                resolve_bind_ip(Some(bad)).is_err(),
                "{bad} must be rejected"
            );
        }
        assert_eq!(resolve_bind_ip(Some(" 127.0.0.1 ")).unwrap(), "127.0.0.1");
        assert_eq!(resolve_bind_ip(Some("100.64.1.2")).unwrap(), "100.64.1.2");
    }

    #[test]
    fn resolve_bind_ip_auto_is_never_wildcard() {
        let ip = resolve_bind_ip(None).unwrap();
        assert_ne!(ip, "0.0.0.0");
        assert!(ip.parse::<std::net::Ipv4Addr>().is_ok());
    }

    #[test]
    fn candidate_servers_prefers_provided_trims_and_dedups() {
        let c = candidate_servers(Some("  https://example.test:9/// ".into()));
        assert_eq!(c[0], "https://example.test:9");
        assert_eq!(c.iter().filter(|u| u.as_str() == c[0]).count(), 1);
        assert!(c.iter().all(|u| !u.ends_with('/') && !u.is_empty()));
        assert_eq!(c.last().unwrap(), "http://127.0.0.1:8001");
        let mut sorted = c.clone();
        sorted.sort();
        sorted.dedup();
        assert_eq!(sorted.len(), c.len());
        // Providing a value already in the default list does not duplicate it.
        let c2 = candidate_servers(Some("http://127.0.0.1:8001/".into()));
        assert_eq!(c2[0], "http://127.0.0.1:8001");
        assert_eq!(c2.iter().filter(|u| u.ends_with(":8001")).count(), 1);
        // Blank input is ignored.
        assert!(
            !candidate_servers(Some("   ".into()))
                .iter()
                .any(|u| u.is_empty())
        );
    }

    fn art(name: &str, size: u64, sha: &str) -> Artifact {
        Artifact {
            name: name.into(),
            os: "linux".into(),
            arch: "x86_64".into(),
            kind: "cli".into(),
            size,
            sha256: sha.into(),
        }
    }

    #[test]
    fn verify_download_checks_size_and_hash() {
        let d = tempfile::tempdir().unwrap();
        let p = d.path().join("f");
        fs::write(&p, b"hello").unwrap();
        let sha = format!("{:x}", Sha256::digest(b"hello"));

        assert!(verify_download(&p, &art("f", 5, &sha)).is_ok());
        // Hex comparison is case-insensitive.
        assert!(verify_download(&p, &art("f", 5, &sha.to_uppercase())).is_ok());

        let e = verify_download(&p, &art("f", 6, &sha)).unwrap_err();
        assert!(e.to_string().contains("size mismatch"));
        let e = verify_download(&p, &art("f", 5, &"0".repeat(64))).unwrap_err();
        assert!(e.to_string().contains("SHA256 verification failed"));
        assert!(verify_download(&d.path().join("missing"), &art("m", 0, "")).is_err());
    }

    #[test]
    fn generate_manifest_lists_and_classifies_artifacts() {
        let d = tempfile::tempdir().unwrap();
        let w = |n: &str, c: &str| fs::write(d.path().join(n), c).unwrap();
        w("b.AppImage", "bb");
        w("a.apk", "a");
        w("c.tar.gz", "c");
        w("tool", "t");
        // Companion checksum is preferred over hashing the file.
        w("tool.sha256", "deadbeef  tool\n");
        // Excluded names.
        w(".hidden", "x");
        w("SHA256SUMS", "x");
        w("manifest.json", "x");
        w("tool.sig", "x");
        fs::create_dir(d.path().join("subdir")).unwrap();

        let m = generate_manifest(d.path());
        let names: Vec<_> = m.artifacts.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(names, ["a.apk", "b.AppImage", "c.tar.gz", "tool"]);
        let kinds: Vec<_> = m.artifacts.iter().map(|a| a.kind.as_str()).collect();
        assert_eq!(
            kinds,
            ["android-apk", "appimage", "cli-archive", "cli-binary"]
        );
        let tool = &m.artifacts[3];
        assert_eq!(tool.sha256, "deadbeef");
        assert_eq!(tool.url, "/download/tool");
        assert_eq!(tool.size, 1);
        assert_eq!(m.artifacts[0].sha256, format!("{:x}", Sha256::digest(b"a")));
        // No signed manifest: falls back to this binary's version.
        assert!(m.signed_manifest.is_none());
        assert_eq!(m.version, CURRENT_VERSION);
    }

    #[test]
    fn generate_manifest_of_missing_dir_is_empty() {
        let d = tempfile::tempdir().unwrap();
        let m = generate_manifest(&d.path().join("nope"));
        assert!(m.artifacts.is_empty());
    }

    /// Serves one canned HTTP response per entry in `replies` on a loopback
    /// port, returning the base URL and a handle yielding each raw request.
    fn fake_server(replies: Vec<Vec<u8>>) -> (String, std::thread::JoinHandle<Vec<String>>) {
        use std::io::{Read, Write};
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", l.local_addr().unwrap());
        let h = std::thread::spawn(move || {
            let mut reqs = Vec::new();
            for reply in replies {
                let (mut c, _) = l.accept().unwrap();
                let mut buf = Vec::new();
                let mut b = [0u8; 1024];
                while !buf.windows(4).any(|w| w == b"\r\n\r\n") {
                    let n = c.read(&mut b).unwrap();
                    if n == 0 {
                        break;
                    }
                    buf.extend_from_slice(&b[..n]);
                }
                reqs.push(String::from_utf8_lossy(&buf).into_owned());
                c.write_all(&reply).unwrap();
            }
            reqs
        });
        (url, h)
    }

    fn reply(status: &str, body: &[u8]) -> Vec<u8> {
        let mut v = format!(
            "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        )
        .into_bytes();
        v.extend_from_slice(body);
        v
    }

    #[tokio::test]
    async fn http_get_returns_status_and_body_and_sends_bearer_token() {
        let (url, h) = fake_server(vec![
            reply("200 OK", b"hello"),
            reply("404 Not Found", b"no"),
        ]);
        let (st, body) = http_get(&url, Some("tok")).await.unwrap();
        assert_eq!((st, body.as_slice()), (200, &b"hello"[..]));
        // Empty token sends no Authorization header; HTTP errors are data, not Err.
        let (st, body) = http_get(&url, Some("")).await.unwrap();
        assert_eq!((st, body.as_slice()), (404, &b"no"[..]));
        let reqs = h.join().unwrap();
        assert!(reqs[0].contains("Bearer tok"), "{}", reqs[0]);
        assert!(reqs[0].contains("termaxal-updater/"));
        assert!(!reqs[1].to_ascii_lowercase().contains("authorization"));
    }

    #[tokio::test]
    async fn http_get_unreachable_server_is_an_error() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", l.local_addr().unwrap());
        drop(l);
        let e = http_get(&url, None).await.unwrap_err();
        assert!(format!("{e:#}").contains("cannot reach"), "{e:#}");
    }

    #[tokio::test]
    async fn download_writes_file_and_checkpoint_and_rejects_http_errors() {
        let d = tempfile::tempdir().unwrap();
        let dest = d.path().join("art.bin");
        let (url, h) = fake_server(vec![reply("200 OK", b"abcdef"), reply("500 Oops", b"")]);
        http_download_to_file(&url, None, &dest, 6, "AB12")
            .await
            .unwrap();
        assert_eq!(fs::read(&dest).unwrap(), b"abcdef");
        assert_eq!(
            fs::read_to_string(dest.with_extension("ckpt")).unwrap(),
            "AB12"
        );

        // A different expected hash discards the stale file; a 500 is an error.
        let e = http_download_to_file(&url, None, &dest, 6, "CD34")
            .await
            .unwrap_err();
        assert!(format!("{e:#}").contains("HTTP 500"), "{e:#}");
        assert!(!dest.exists());
        h.join().unwrap();
    }

    #[tokio::test]
    async fn download_resumes_partial_file_with_range_request() {
        let d = tempfile::tempdir().unwrap();
        let dest = d.path().join("art.bin");
        fs::write(&dest, b"abc").unwrap();
        fs::write(dest.with_extension("ckpt"), "ab12\n").unwrap();
        let (url, h) = fake_server(vec![reply("206 Partial Content", b"def")]);
        // Checkpoint match is case-insensitive and tolerates trailing whitespace.
        http_download_to_file(&url, None, &dest, 6, "AB12")
            .await
            .unwrap();
        assert_eq!(fs::read(&dest).unwrap(), b"abcdef");
        let reqs = h.join().unwrap();
        assert!(
            reqs[0].to_ascii_lowercase().contains("range: bytes=3-"),
            "{}",
            reqs[0]
        );
    }

    #[tokio::test]
    async fn download_of_complete_cached_file_makes_no_request() {
        let d = tempfile::tempdir().unwrap();
        let dest = d.path().join("art.bin");
        fs::write(&dest, b"abcdef").unwrap();
        fs::write(dest.with_extension("ckpt"), "ab12").unwrap();
        // Nothing listens on this URL: any request would fail.
        http_download_to_file("http://127.0.0.1:1/x", None, &dest, 6, "ab12")
            .await
            .unwrap();
        assert_eq!(fs::read(&dest).unwrap(), b"abcdef");
    }
}
