//! Error type shared by the engine and mapped 1:1 onto JSON-RPC error codes.

use serde_json::{Value, json};

/// JSON-RPC error codes. Standard codes are negative per the spec; the
/// application range (-32000..-32099) carries Termaxal-specific failures so
/// external clients can branch on them without string matching.
pub mod code {
    pub const PARSE_ERROR: i64 = -32700;
    pub const INVALID_REQUEST: i64 = -32600;
    pub const METHOD_NOT_FOUND: i64 = -32601;
    pub const INVALID_PARAMS: i64 = -32602;
    pub const INTERNAL: i64 = -32603;

    pub const HOST_KEY_UNKNOWN: i64 = -32010;
    pub const HOST_KEY_CHANGED: i64 = -32011;
    pub const AUTH_FAILED: i64 = -32012;
    pub const CONNECT_FAILED: i64 = -32013;
    pub const PORT_IN_USE: i64 = -32014;
    pub const NOT_FOUND: i64 = -32015;
    pub const UNSUPPORTED: i64 = -32016;
    pub const CHANNEL_FAILED: i64 = -32017;
    pub const VAULT_LOCKED: i64 = -32018;
    pub const VAULT_AUTH_FAILED: i64 = -32019;
    pub const PASSPHRASE_REQUIRED: i64 = -32020;
    pub const VPN_DISCONNECTED: i64 = -32021;
}

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("unknown host key for {host}:{port} ({algorithm} {fingerprint})")]
    HostKeyUnknown {
        host: String,
        port: u16,
        algorithm: String,
        fingerprint: String,
    },

    #[error(
        "HOST KEY CHANGED for {host}:{port} (now {fingerprint}, conflicts with {known_hosts}:{line}); refusing to connect"
    )]
    HostKeyChanged {
        host: String,
        port: u16,
        fingerprint: String,
        known_hosts: String,
        line: usize,
    },

    #[error(
        "authentication failed for {user} at {host} (username source: {user_source}; server accepts: {methods:?}); tried {tried:?}"
    )]
    AuthFailed {
        user: String,
        host: String,
        tried: Vec<String>,
        user_source: String,
        methods: Vec<String>,
    },

    #[error(
        "{}",
        if *wrong_passphrase {
            format!("incorrect passphrase for encrypted SSH key {key_path} (connecting to {host})")
        } else {
            format!("passphrase required for encrypted SSH key {key_path} (connecting to {host})")
        }
    )]
    PassphraseRequired {
        key_path: String,
        host: String,
        wrong_passphrase: bool,
    },

    #[error("{reason} {hint}")]
    VpnDisconnected {
        vpn_kind: String,
        vpn_name: String,
        target: String,
        reason: String,
        hint: String,
    },

    #[error("could not connect to {target}: {reason}")]
    ConnectFailed { target: String, reason: String },

    #[error("local address {addr} is already in use")]
    PortInUse { addr: String },

    #[error("{0} not found")]
    NotFound(String),

    #[error("invalid parameter: {0}")]
    InvalidParams(String),

    #[error("unsupported: {0}")]
    Unsupported(String),

    #[error("remote refused channel to {target}: {reason}")]
    ChannelFailed { target: String, reason: String },

    #[error("vault is locked")]
    VaultLocked,

    #[error("vault authentication failed: incorrect password or corrupted envelope")]
    VaultAuthFailed,

    #[error("ssh: {0}")]
    Ssh(#[from] russh::Error),

    #[error("io: {0}")]
    Io(#[from] std::io::Error),

    #[error("{0}")]
    Other(String),
}

pub type Result<T, E = Error> = std::result::Result<T, E>;

impl Error {
    pub fn code(&self) -> i64 {
        match self {
            Error::HostKeyUnknown { .. } => code::HOST_KEY_UNKNOWN,
            Error::HostKeyChanged { .. } => code::HOST_KEY_CHANGED,
            Error::AuthFailed { .. } => code::AUTH_FAILED,
            Error::PassphraseRequired { .. } => code::PASSPHRASE_REQUIRED,
            Error::VpnDisconnected { .. } => code::VPN_DISCONNECTED,
            Error::ConnectFailed { .. } => code::CONNECT_FAILED,
            Error::PortInUse { .. } => code::PORT_IN_USE,
            Error::NotFound(_) => code::NOT_FOUND,
            Error::InvalidParams(_) => code::INVALID_PARAMS,
            Error::Unsupported(_) => code::UNSUPPORTED,
            Error::ChannelFailed { .. } => code::CHANNEL_FAILED,
            Error::VaultLocked => code::VAULT_LOCKED,
            Error::VaultAuthFailed => code::VAULT_AUTH_FAILED,
            Error::Ssh(_) | Error::Io(_) | Error::Other(_) => code::INTERNAL,
        }
    }

    /// Machine-readable details attached to the JSON-RPC error object.
    pub fn data(&self) -> Option<Value> {
        match self {
            Error::HostKeyUnknown {
                host,
                port,
                algorithm,
                fingerprint,
            } => Some(json!({
                "host": host, "port": port, "algorithm": algorithm, "fingerprint": fingerprint
            })),
            Error::HostKeyChanged {
                host,
                port,
                fingerprint,
                known_hosts,
                line,
            } => Some(json!({
                "host": host, "port": port, "fingerprint": fingerprint,
                "known_hosts": known_hosts, "line": line
            })),
            Error::AuthFailed {
                user,
                host,
                tried,
                user_source,
                methods,
            } => Some(json!({
                "user": user, "host": host, "tried": tried,
                "user_source": user_source, "methods": methods
            })),
            Error::PassphraseRequired {
                key_path,
                host,
                wrong_passphrase,
            } => Some(json!({
                "key_path": key_path,
                "host": host,
                "wrong_passphrase": wrong_passphrase
            })),
            Error::VpnDisconnected {
                vpn_kind,
                vpn_name,
                target,
                reason,
                hint,
            } => Some(json!({
                "vpn_kind": vpn_kind,
                "vpn_name": vpn_name,
                "target": target,
                "reason": reason,
                "hint": hint
            })),
            Error::PortInUse { addr } => Some(json!({ "addr": addr })),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn all_variants() -> Vec<(Error, i64)> {
        vec![
            (
                Error::HostKeyUnknown {
                    host: "h".into(),
                    port: 22,
                    algorithm: "ssh-ed25519".into(),
                    fingerprint: "SHA256:x".into(),
                },
                code::HOST_KEY_UNKNOWN,
            ),
            (
                Error::HostKeyChanged {
                    host: "h".into(),
                    port: 22,
                    fingerprint: "SHA256:y".into(),
                    known_hosts: "/kh".into(),
                    line: 3,
                },
                code::HOST_KEY_CHANGED,
            ),
            (
                Error::AuthFailed {
                    user: "u".into(),
                    host: "h".into(),
                    tried: vec!["agent".into()],
                    user_source: "cli".into(),
                    methods: vec!["publickey".into()],
                },
                code::AUTH_FAILED,
            ),
            (
                Error::PassphraseRequired {
                    key_path: "/k".into(),
                    host: "h".into(),
                    wrong_passphrase: false,
                },
                code::PASSPHRASE_REQUIRED,
            ),
            (
                Error::VpnDisconnected {
                    vpn_kind: "tailscale".into(),
                    vpn_name: "ts".into(),
                    target: "h".into(),
                    reason: "down.".into(),
                    hint: "run tailscale up".into(),
                },
                code::VPN_DISCONNECTED,
            ),
            (
                Error::ConnectFailed {
                    target: "h".into(),
                    reason: "r".into(),
                },
                code::CONNECT_FAILED,
            ),
            (Error::PortInUse { addr: "a".into() }, code::PORT_IN_USE),
            (Error::NotFound("x".into()), code::NOT_FOUND),
            (Error::InvalidParams("x".into()), code::INVALID_PARAMS),
            (Error::Unsupported("x".into()), code::UNSUPPORTED),
            (
                Error::ChannelFailed {
                    target: "t".into(),
                    reason: "r".into(),
                },
                code::CHANNEL_FAILED,
            ),
            (Error::VaultLocked, code::VAULT_LOCKED),
            (Error::VaultAuthFailed, code::VAULT_AUTH_FAILED),
            (Error::Io(std::io::Error::other("io")), code::INTERNAL),
            (Error::Other("o".into()), code::INTERNAL),
        ]
    }

    #[test]
    fn every_variant_maps_to_its_code() {
        for (e, c) in all_variants() {
            assert_eq!(e.code(), c, "{e:?}");
        }
    }

    #[test]
    fn application_codes_are_distinct_and_in_reserved_range() {
        let app = [
            code::HOST_KEY_UNKNOWN,
            code::HOST_KEY_CHANGED,
            code::AUTH_FAILED,
            code::CONNECT_FAILED,
            code::PORT_IN_USE,
            code::NOT_FOUND,
            code::UNSUPPORTED,
            code::CHANNEL_FAILED,
            code::VAULT_LOCKED,
            code::VAULT_AUTH_FAILED,
            code::PASSPHRASE_REQUIRED,
            code::VPN_DISCONNECTED,
        ];
        let mut seen = std::collections::HashSet::new();
        for c in app {
            assert!((-32099..=-32000).contains(&c), "{c} outside app range");
            assert!(seen.insert(c), "duplicate code {c}");
        }
    }

    #[test]
    fn data_is_present_only_for_structured_variants() {
        for (e, _) in all_variants() {
            let expect = matches!(
                e,
                Error::HostKeyUnknown { .. }
                    | Error::HostKeyChanged { .. }
                    | Error::AuthFailed { .. }
                    | Error::PassphraseRequired { .. }
                    | Error::VpnDisconnected { .. }
                    | Error::PortInUse { .. }
            );
            assert_eq!(e.data().is_some(), expect, "{e:?}");
        }
    }

    #[test]
    fn host_key_data_exposes_fingerprint_fields() {
        let e = Error::HostKeyChanged {
            host: "h".into(),
            port: 2222,
            fingerprint: "SHA256:y".into(),
            known_hosts: "/kh".into(),
            line: 3,
        };
        assert_eq!(
            e.data().unwrap(),
            json!({"host": "h", "port": 2222, "fingerprint": "SHA256:y", "known_hosts": "/kh", "line": 3})
        );
    }

    #[test]
    fn passphrase_message_distinguishes_wrong_from_missing() {
        let mk = |wrong| Error::PassphraseRequired {
            key_path: "/k".into(),
            host: "h".into(),
            wrong_passphrase: wrong,
        };
        assert_eq!(
            mk(false).to_string(),
            "passphrase required for encrypted SSH key /k (connecting to h)"
        );
        assert_eq!(
            mk(true).to_string(),
            "incorrect passphrase for encrypted SSH key /k (connecting to h)"
        );
        assert_eq!(mk(true).data().unwrap()["wrong_passphrase"], json!(true));
    }
}
