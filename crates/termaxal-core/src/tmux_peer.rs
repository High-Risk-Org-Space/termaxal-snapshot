// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license
// that can be found in the LICENSE file at the root of the repository.

//! Size of the "physical" terminal behind a shared tmux session.
//!
//! A local shell often runs `tmux attach` to a session that is also attached from
//! the user's own terminal emulator, outside Termaxal. tmux then has two clients
//! of different sizes and draws the window at only one of them (by default the
//! most recently active), so whichever view has the other size shows clipped or
//! padded content. Termaxal avoids that by sizing its own tmux client like the
//! other one; this module finds that other client's size.

use std::os::fd::{AsRawFd, OwnedFd};
use std::time::Duration;

pub use crate::protocol::TmuxPeer;

/// The process group in the foreground of the PTY behind `master`.
fn foreground_pgid(master: &OwnedFd) -> Option<libc::pid_t> {
    let pgid = unsafe { libc::tcgetpgrp(master.as_raw_fd()) };
    (pgid > 0).then_some(pgid)
}

/// Process name, argument list and `TMUX_TMPDIR` of `pid`.
#[cfg(target_os = "linux")]
fn process_info(pid: libc::pid_t) -> Option<(String, Vec<String>, Option<String>)> {
    let comm = std::fs::read_to_string(format!("/proc/{pid}/comm")).ok()?;
    let args = std::fs::read(format!("/proc/{pid}/cmdline"))
        .ok()?
        .split(|b| *b == 0)
        .filter(|a| !a.is_empty())
        .map(|a| String::from_utf8_lossy(a).into_owned())
        .collect();
    let tmpdir = std::fs::read(format!("/proc/{pid}/environ"))
        .ok()
        .and_then(|env| {
            env.split(|b| *b == 0).find_map(|kv| {
                kv.strip_prefix(b"TMUX_TMPDIR=")
                    .map(|v| String::from_utf8_lossy(v).into_owned())
            })
        });
    Some((comm.trim().to_string(), args, tmpdir))
}

#[cfg(not(target_os = "linux"))]
fn process_info(pid: libc::pid_t) -> Option<(String, Vec<String>, Option<String>)> {
    let ps = |field: &str| {
        std::process::Command::new("ps")
            .args(["-o", field, "-p", &pid.to_string()])
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
    };
    let comm = ps("comm=")?;
    let comm = comm.rsplit('/').next().unwrap_or(&comm).to_string();
    let args = ps("args=")?
        .split_whitespace()
        .map(str::to_string)
        .collect();
    Some((comm, args, None))
}

/// tmux server sockets a client started with `args` may be talking to: the one
/// its `-S`/`-L` options name, if they are still visible (tmux overwrites its
/// argument list with "tmux: client" on Linux), then every socket in the socket
/// directories it could be using.
fn candidate_sockets(args: &[String], tmpdir: Option<String>) -> Vec<String> {
    let uid = unsafe { libc::getuid() };
    let mut dirs: Vec<String> = Vec::new();
    for d in [
        tmpdir,
        std::env::var("TMUX_TMPDIR").ok(),
        Some("/tmp".to_string()),
    ]
    .into_iter()
    .flatten()
    {
        if d.is_empty() {
            continue;
        }
        let dir = format!("{}/tmux-{uid}", d.trim_end_matches('/'));
        if !dirs.contains(&dir) {
            dirs.push(dir);
        }
    }

    let mut out = Vec::new();
    let mut it = args.iter().skip(1);
    while let Some(a) = it.next() {
        let value = |rest: &str, it: &mut std::iter::Skip<std::slice::Iter<String>>| {
            if rest.is_empty() {
                it.next().cloned()
            } else {
                Some(rest.to_string())
            }
        };
        if let Some(rest) = a.strip_prefix("-S") {
            if let Some(p) = value(rest, &mut it) {
                out.push(p);
            }
        } else if let Some(rest) = a.strip_prefix("-L") {
            if let (Some(n), Some(dir)) = (value(rest, &mut it), dirs.first()) {
                out.push(format!("{dir}/{n}"));
            }
        } else if !a.starts_with('-') {
            break; // the tmux command (attach, new, ...) ends the global options
        }
    }

    for dir in &dirs {
        let default = format!("{dir}/default");
        let mut names: Vec<String> = std::fs::read_dir(dir)
            .into_iter()
            .flatten()
            .flatten()
            .filter(|e| {
                use std::os::unix::fs::FileTypeExt;
                e.file_type().is_ok_and(|t| t.is_socket())
            })
            .map(|e| e.path().to_string_lossy().into_owned())
            .collect();
        names.sort_by_key(|n| n != &default); // the default server first
        for n in names {
            if !out.contains(&n) {
                out.push(n);
            }
        }
    }
    out
}

// Space-separated: tmux prints a tab in -F output as "_". None of these fields
// contains spaces (flags are comma-separated, session ids look like "$3").
const CLIENT_FORMAT: &str = "#{client_tty} #{session_id} #{client_width} #{client_height} #{client_activity} #{client_flags}";

/// Picks, from `list-clients` output, the most recently active client other than
/// `own_tty` that is attached to the same session as `own_tty`.
pub fn pick_peer(list: &str, own_tty: &str) -> Option<TmuxPeer> {
    struct Client<'a> {
        tty: &'a str,
        session: &'a str,
        cols: u32,
        rows: u32,
        activity: u64,
        control: bool,
    }
    let clients: Vec<Client> = list
        .lines()
        .filter_map(|l| {
            let f: Vec<&str> = l.split_whitespace().collect();
            if f.len() < 5 {
                return None;
            }
            Some(Client {
                tty: f[0],
                session: f[1],
                cols: f[2].parse().ok()?,
                rows: f[3].parse().ok()?,
                activity: f[4].parse().unwrap_or(0),
                control: f.get(5).is_some_and(|fl| fl.contains("control-mode")),
            })
        })
        .collect();
    let own = clients.iter().find(|c| c.tty == own_tty)?;
    clients
        .iter()
        .filter(|c| {
            c.tty != own_tty && c.session == own.session && !c.control && c.cols > 0 && c.rows > 0
        })
        .max_by_key(|c| c.activity)
        .map(|c| TmuxPeer {
            cols: c.cols,
            rows: c.rows,
        })
}

/// If the PTY's foreground process is a tmux client, the size of the other
/// client attached to the same session (see [`pick_peer`]).
pub async fn peer_size(master: &OwnedFd, own_tty: &str) -> Option<TmuxPeer> {
    let pgid = foreground_pgid(master)?;
    let (comm, args, tmpdir) = tokio::task::spawn_blocking(move || process_info(pgid))
        .await
        .ok()??;
    if !comm.starts_with("tmux") {
        return None;
    }
    let sockets = tokio::task::spawn_blocking(move || candidate_sockets(&args, tmpdir))
        .await
        .ok()?;
    tracing::debug!("tmux client {pgid} on {own_tty}; candidate sockets {sockets:?}");
    for socket in sockets.iter().take(16) {
        let Ok(Ok(out)) = tokio::time::timeout(
            Duration::from_secs(2),
            tokio::process::Command::new("tmux")
                .args(["-S", socket, "list-clients", "-F", CLIENT_FORMAT])
                .stdin(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .kill_on_drop(true)
                .output(),
        )
        .await
        else {
            continue;
        };
        if !out.status.success() {
            continue;
        }
        let list = String::from_utf8_lossy(&out.stdout);
        tracing::trace!("tmux {socket} clients:\n{list}");
        // This shell's client is on this server: its answer is final.
        if list
            .lines()
            .any(|l| l.split_whitespace().next() == Some(own_tty))
        {
            return pick_peer(&list, own_tty);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(v: &[&str]) -> Vec<String> {
        v.iter().map(|x| x.to_string()).collect()
    }

    #[test]
    fn sockets_from_args() {
        let uid = unsafe { libc::getuid() };
        let first = |a: &[&str], t: Option<&str>| {
            candidate_sockets(&s(a), t.map(str::to_string))
                .first()
                .cloned()
        };
        let none = Some("/nonexistent-tmux-test");
        assert_eq!(
            first(&["tmux", "-L", "w", "a"], none),
            Some(format!("/nonexistent-tmux-test/tmux-{uid}/w"))
        );
        assert_eq!(
            first(&["tmux", "-Lw", "a"], Some("/nonexistent-tmux-test/")),
            Some(format!("/nonexistent-tmux-test/tmux-{uid}/w"))
        );
        assert_eq!(
            first(&["tmux", "-S", "/x/s", "a"], none),
            Some("/x/s".to_string())
        );
        // An -L after the command belongs to the command, not tmux.
        assert!(
            !candidate_sockets(&s(&["tmux", "new", "-L", "x"]), none.map(str::to_string))
                .iter()
                .any(|p| p.ends_with("/x"))
        );
    }

    #[test]
    fn picks_latest_other_client_in_same_session() {
        let list = "/dev/pts/3 $0 233 59 100 \n\
                    /dev/pts/1 $0 162 35 90 attached,focused,UTF-8\n\
                    /dev/pts/7 $0 80 24 50 \n\
                    /dev/pts/9 $1 300 90 999 \n\
                    /dev/pts/5 $0 10 10 9999 attached,control-mode\n";
        assert_eq!(
            pick_peer(list, "/dev/pts/3"),
            Some(TmuxPeer {
                cols: 162,
                rows: 35
            })
        );
        assert_eq!(pick_peer(list, "/dev/pts/9"), None);
        assert_eq!(pick_peer(list, "/dev/pts/4"), None);
    }

    #[test]
    fn pick_peer_ignores_malformed_and_zero_sized_clients() {
        let list = "garbage\n\
                    /dev/pts/3 $0 100 30 1\n\
                    /dev/pts/4 $0 notnum 30 500\n\
                    /dev/pts/6 $0 0 30 400\n\
                    /dev/pts/8 $0 90 28 x\n";
        // pts/4 (bad cols) and pts/6 (zero width) are skipped; pts/8's bad
        // activity parses as 0 but it is still the only valid peer.
        assert_eq!(
            pick_peer(list, "/dev/pts/3"),
            Some(TmuxPeer { cols: 90, rows: 28 })
        );
        assert_eq!(pick_peer("", "/dev/pts/3"), None);
    }

    #[test]
    fn discovers_sockets_with_default_first() {
        let uid = unsafe { libc::getuid() };
        let t = tempfile::tempdir().unwrap();
        let dir = t.path().join(format!("tmux-{uid}"));
        std::fs::create_dir(&dir).unwrap();
        let _a = std::os::unix::net::UnixListener::bind(dir.join("aaa")).unwrap();
        let _d = std::os::unix::net::UnixListener::bind(dir.join("default")).unwrap();
        std::fs::write(dir.join("not-a-socket"), b"").unwrap();

        let tmp = Some(t.path().display().to_string());
        let found = candidate_sockets(&s(&["tmux", "attach"]), tmp.clone());
        let ours: Vec<_> = found
            .iter()
            .filter(|p| p.starts_with(&dir.display().to_string()))
            .cloned()
            .collect();
        assert_eq!(
            ours,
            [
                dir.join("default").display().to_string(),
                dir.join("aaa").display().to_string()
            ]
        );

        // An explicit -S comes first and is not duplicated by the scan.
        let explicit = dir.join("aaa").display().to_string();
        let found = candidate_sockets(&s(&["tmux", "-S", &explicit, "attach"]), tmp);
        assert_eq!(found[0], explicit);
        assert_eq!(found.iter().filter(|p| **p == explicit).count(), 1);
    }
}
