// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license
// that can be found in the LICENSE file at the root of the repository.

//! Redaction helpers so daemon logs do not leak local usernames, home paths,
//! remote usernames, or IP addresses/hostnames.

use std::path::Path;

/// Replace the current user's home directory (or generic `/home/<user>`,
/// `/Users/<user>`, `C:\Users\<user>` prefixes) with `<HOME>`.
pub fn redact_path(path: &Path) -> String {
    let raw = path.display().to_string();
    redact_path_str(&raw)
}

pub fn redact_path_str(raw: &str) -> String {
    if let Some(home) = crate::target::home_dir() {
        let home_str = home.display().to_string();
        if !home_str.is_empty() && raw.starts_with(&home_str) {
            return format!("<HOME>{}", &raw[home_str.len()..]);
        }
    }
    // Generic Unix `/home/<user>` or `/Users/<user>`
    for prefix in ["/home/", "/Users/"] {
        if let Some(rest) = raw.strip_prefix(prefix) {
            if let Some(slash) = rest.find('/') {
                return format!("<HOME>{}", &rest[slash..]);
            }
            return "<HOME>".to_string();
        }
    }
    // Generic Windows `X:\Users\<user>`
    let bytes = raw.as_bytes();
    if bytes.len() > 9
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && (bytes[2] == b'\\' || bytes[2] == b'/')
    {
        let sep = bytes[2] as char;
        let after_drive = &raw[3..];
        // `get` rather than `[..5]`: a non-ASCII path may not have a char
        // boundary at byte 5. On a match the first 5 bytes are ASCII.
        if after_drive.len() >= 6
            && after_drive
                .get(..5)
                .is_some_and(|p| p.eq_ignore_ascii_case("Users"))
        {
            let after_users = &after_drive[5..];
            if let Some(rest) = after_users
                .strip_prefix('\\')
                .or_else(|| after_users.strip_prefix('/'))
            {
                if let Some(next_sep) = rest.find(['\\', '/']) {
                    return format!("<HOME>{}", &rest[next_sep..]);
                }
                let _ = sep;
                return "<HOME>".to_string();
            }
        }
    }
    raw.to_string()
}

/// Redact a `host:port` target for logging, preserving loopback addresses and port.
pub fn redact_host_port(host: &str, port: u16) -> String {
    if is_loopback(host) {
        format!("{host}:{port}")
    } else {
        format!("<host>:{port}")
    }
}

/// Redact a session key of the form `user@host:port` or `user@host:port via ...`.
pub fn redact_session_key(key: &str) -> String {
    let (main, via) = match key.split_once(" via ") {
        Some((m, _)) => (m, true),
        None => (key, false),
    };
    let host_port = main.rsplit_once('@').map(|(_, hp)| hp).unwrap_or(main);
    let redacted_hp = if let Some((h, p)) = host_port.rsplit_once(':') {
        if let Ok(port) = p.parse::<u16>() {
            let clean_h = h.trim_start_matches('[').trim_end_matches(']');
            redact_host_port(clean_h, port)
        } else {
            "<host>".to_string()
        }
    } else if is_loopback(host_port) {
        host_port.to_string()
    } else {
        "<host>".to_string()
    };
    if via {
        format!("<user>@{redacted_hp} via <jump>")
    } else {
        format!("<user>@{redacted_hp}")
    }
}

fn is_loopback(host: &str) -> bool {
    host.eq_ignore_ascii_case("localhost") || host == "127.0.0.1" || host == "::1"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redacts_paths() {
        assert_eq!(
            redact_path_str(r"C:\Users\alice\.ssh\known_hosts"),
            r"<HOME>\.ssh\known_hosts"
        );
        assert_eq!(
            redact_path_str("/home/alice/.ssh/id_ed25519"),
            "<HOME>/.ssh/id_ed25519"
        );
        assert_eq!(
            redact_path_str("/Users/alice/Downloads/app"),
            "<HOME>/Downloads/app"
        );
    }

    #[test]
    fn redacts_session_keys() {
        assert_eq!(
            redact_session_key("alice@100.101.219.74:22"),
            "<user>@<host>:22"
        );
        assert_eq!(
            redact_session_key("alice@prod.example.com:2222 via bastion"),
            "<user>@<host>:2222 via <jump>"
        );
        assert_eq!(
            redact_session_key("alice@127.0.0.1:2222"),
            "<user>@127.0.0.1:2222"
        );
    }

    #[test]
    fn non_ascii_windows_like_paths_do_not_panic() {
        // Slicing the 5 bytes after the drive used to split a multi-byte char.
        assert_eq!(redact_path_str(r"C:\ééé\file.txt"), r"C:\ééé\file.txt");
        assert_eq!(redact_path_str(r"D:\Données\x"), r"D:\Données\x");
    }

    #[test]
    fn redacts_generic_home_roots_and_windows_variants() {
        assert_eq!(redact_path_str("/home/alice"), "<HOME>");
        assert_eq!(redact_path_str("/Users/bob"), "<HOME>");
        assert_eq!(redact_path_str("c:/users/Alice/.ssh"), "<HOME>/.ssh");
        assert_eq!(redact_path_str(r"C:\Users\alice"), "<HOME>");
        assert_eq!(
            redact_path_str("/etc/ssh/sshd_config"),
            "/etc/ssh/sshd_config"
        );
        assert_eq!(
            redact_path_str(r"C:\Program Files\x"),
            r"C:\Program Files\x"
        );
        assert_eq!(redact_path(Path::new("/home/a/b")), "<HOME>/b");
    }

    #[test]
    fn host_port_keeps_only_loopback() {
        assert_eq!(redact_host_port("localhost", 22), "localhost:22");
        assert_eq!(redact_host_port("LOCALHOST", 22), "LOCALHOST:22");
        assert_eq!(redact_host_port("::1", 8022), "::1:8022");
        assert_eq!(redact_host_port("10.0.0.1", 22), "<host>:22");
        assert_eq!(redact_host_port("db.internal", 5432), "<host>:5432");
    }

    #[test]
    fn session_key_edge_cases() {
        assert_eq!(redact_session_key("me@[::1]:22"), "<user>@::1:22");
        assert_eq!(
            redact_session_key("me@[2001:db8::1]:22"),
            "<user>@<host>:22"
        );
        assert_eq!(redact_session_key("me@host:notaport"), "<user>@<host>");
        assert_eq!(redact_session_key("localhost"), "<user>@localhost");
        assert_eq!(redact_session_key("secret.example"), "<user>@<host>");
        assert_eq!(
            redact_session_key("a@localhost:22 via b@jump:22"),
            "<user>@localhost:22 via <jump>"
        );
    }
}
