//! Device Handoff & Session Transfer (Spec §2.6).
//!
//! Enables seamless transfer of active terminal sessions, connection context,
//! and port-forward configurations between mobile devices and desktop workstations.

use rand_core::{OsRng, RngCore};
use serde::{Deserialize, Serialize};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::error::{Error, Result};

pub const HANDOFF_SCHEME: &str = "termaxal://handoff?token=";
pub const DEFAULT_HANDOFF_TTL_SECS: u64 = 86400; // 24 hours

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HandoffTunnel {
    pub kind: String,
    pub remote_host: String,
    pub remote_port: u16,
    pub local_port: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HandoffPayload {
    pub version: u32,
    pub session_token: String,
    pub host: String,
    pub command: Option<String>,
    pub cwd: Option<String>,
    pub shell_id: Option<u64>,
    pub active_tunnels: Vec<HandoffTunnel>,
    pub timestamp: u64,
    /// Hex HMAC-SHA256 over the canonical JSON of this payload (with `sig`
    /// unset). Additive field: older clients ignore it, older tokens lack it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sig: Option<String>,
}

/// Env: signature checking is ON by default. Set to `0`/`false` to accept
/// unsigned or unverifiable tokens (legacy peers).
pub const ENV_REQUIRE_SIGNED: &str = "TERMAXAL_HANDOFF_REQUIRE_SIGNED";
/// Env: shared secret (>=16 chars) overriding the per-install key file, so
/// several devices can verify each other's tokens.
pub const ENV_SECRET: &str = "TERMAXAL_HANDOFF_SECRET";
/// Tokens dated further in the future than this are rejected (clock skew).
const MAX_FUTURE_SKEW_SECS: u64 = 600;
const MAX_TOKEN_LEN: usize = 64 * 1024;

fn hmac_sha256(key: &[u8], msg: &[u8]) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    let mut k = zeroize::Zeroizing::new([0u8; 64]);
    if key.len() > 64 {
        k[..32].copy_from_slice(&Sha256::digest(key));
    } else {
        k[..key.len()].copy_from_slice(key);
    }
    let mut inner = Sha256::new();
    inner.update(k.map(|b| b ^ 0x36));
    inner.update(msg);
    let ih = inner.finalize();
    let mut outer = Sha256::new();
    outer.update(k.map(|b| b ^ 0x5c));
    outer.update(ih);
    outer.finalize().into()
}

fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    use subtle::ConstantTimeEq;
    a.len() == b.len() && bool::from(a.ct_eq(b))
}

fn to_hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

const MIN_SECRET_LEN: usize = 16;
const MIN_KEY_FILE_LEN: usize = 32;

/// Signing key: `$TERMAXAL_HANDOFF_SECRET`, else `<config_dir>/handoff.key`
/// (random, created owner-only on first use).
fn signing_key() -> Result<zeroize::Zeroizing<Vec<u8>>> {
    signing_key_in(
        std::env::var_os(ENV_SECRET).as_deref(),
        &crate::paths::config_dir(),
        true,
    )
}

/// Verify-only: never creates or modifies anything; fails closed if no key.
fn existing_signing_key() -> Result<zeroize::Zeroizing<Vec<u8>>> {
    signing_key_in(
        std::env::var_os(ENV_SECRET).as_deref(),
        &crate::paths::config_dir(),
        false,
    )
}

fn signing_key_in(
    secret: Option<&std::ffi::OsStr>,
    config_dir: &std::path::Path,
    create: bool,
) -> Result<zeroize::Zeroizing<Vec<u8>>> {
    use zeroize::Zeroizing;
    if let Some(s) = secret {
        let s = s
            .to_str()
            .ok_or_else(|| Error::Other(format!("{ENV_SECRET} must be valid UTF-8")))?;
        if s.len() < MIN_SECRET_LEN {
            return Err(Error::Other(format!(
                "{ENV_SECRET} must be >= {MIN_SECRET_LEN} bytes"
            )));
        }
        return Ok(Zeroizing::new(s.as_bytes().to_vec()));
    }
    let path = config_dir.join("handoff.key");
    if !create {
        return read_key_file(&path)?.ok_or_else(|| {
            Error::Other(format!(
                "no handoff signing key ({} missing and {ENV_SECRET} unset)",
                path.display()
            ))
        });
    }
    crate::paths::ensure_private_dir(config_dir)?;
    if let Some(k) = read_key_file(&path)? {
        return Ok(k);
    }
    // Create atomically: write a private temp file, then hard-link it into
    // place (fails if it exists), so readers never observe a partial key.
    use std::io::Write;
    let mut raw = Zeroizing::new([0u8; 32]);
    OsRng.fill_bytes(&mut *raw);
    let hex = Zeroizing::new(to_hex(&*raw));
    // Suffix is independent of the key material.
    let mut sfx = [0u8; 8];
    OsRng.fill_bytes(&mut sfx);
    let tmp = config_dir.join(format!(".handoff.key.{}.tmp", to_hex(&sfx)));
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut f = opts.open(&tmp)?;
    let res = f
        .write_all(hex.as_bytes())
        .and_then(|_| f.sync_all())
        .and_then(|_| match std::fs::hard_link(&tmp, &path) {
            // Some filesystems (e.g. Android app data under SELinux) forbid
            // link(2): fall back to rename, unless a key appeared meanwhile.
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::PermissionDenied | std::io::ErrorKind::Unsupported
                ) =>
            {
                if std::fs::symlink_metadata(&path).is_ok() {
                    Err(std::io::ErrorKind::AlreadyExists.into())
                } else {
                    std::fs::rename(&tmp, &path)
                }
            }
            r => r,
        });
    drop(f);
    let _ = std::fs::remove_file(&tmp);
    match res {
        Ok(()) => Ok(Zeroizing::new(hex.as_bytes().to_vec())),
        // Lost a creation race: use the winner's (complete) key.
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => read_key_file(&path)?
            .ok_or_else(|| Error::Other("handoff.key vanished during creation".into())),
        Err(e) => Err(e.into()),
    }
}

/// Reads and validates an existing key file. `Ok(None)` if absent; an error if
/// present but unsafe (symlink, not ours, group/world accessible) or too short.
fn read_key_file(path: &std::path::Path) -> Result<Option<zeroize::Zeroizing<Vec<u8>>>> {
    let meta = match std::fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    if !meta.is_file() {
        return Err(Error::Other(format!(
            "{} is not a regular file",
            path.display()
        )));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if meta.uid() != unsafe { libc::geteuid() } {
            return Err(Error::Other(format!(
                "{} is not owned by the current user",
                path.display()
            )));
        }
        if meta.mode() & 0o077 != 0 {
            return Err(Error::Other(format!(
                "{} must not be accessible by group/others (chmod 600)",
                path.display()
            )));
        }
    }
    let raw = zeroize::Zeroizing::new(std::fs::read(path)?);
    let t = raw.trim_ascii();
    if t.len() < MIN_KEY_FILE_LEN {
        return Err(Error::Other(format!(
            "{} is too short (need >= {MIN_KEY_FILE_LEN} bytes); delete it to regenerate",
            path.display()
        )));
    }
    Ok(Some(zeroize::Zeroizing::new(t.to_vec())))
}

/// Default ON; only an explicit `0`/`false` opts out.
fn require_signed() -> bool {
    parse_require_signed(std::env::var(ENV_REQUIRE_SIGNED).ok().as_deref())
}

/// Pure parser for [`ENV_REQUIRE_SIGNED`]: only `0`/`false` (trimmed,
/// case-insensitive) opt out; unset, empty or anything else stays enforced.
fn parse_require_signed(v: Option<&str>) -> bool {
    !v.is_some_and(|v| {
        let v = v.trim();
        v == "0" || v.eq_ignore_ascii_case("false")
    })
}

fn err_unsigned() -> Error {
    Error::InvalidParams(
        "handoff token is unsigned (created by a legacy/unsigned peer). Re-create it with an \
updated Termaxal, or (legacy peers only) set TERMAXAL_HANDOFF_REQUIRE_SIGNED=0 on this \
device. WARNING: that disables signature verification entirely, so forged or modified tokens \
are accepted too"
            .into(),
    )
}

fn err_mismatch() -> Error {
    Error::InvalidParams(
        "handoff token signature does not match: it was signed with a different secret, or was \
modified. Set the same TERMAXAL_HANDOFF_SECRET on both devices (or copy the sender's \
handoff.key to this device's config dir with mode 600), or re-create the token on the \
sending device"
            .into(),
    )
}

fn err_no_key(detail: &str) -> Error {
    Error::InvalidParams(format!(
        "cannot verify handoff token signature: {detail}. Set TERMAXAL_HANDOFF_SECRET to the \
same secret as the sending device (>=16 chars, e.g. `openssl rand -hex 32`) or copy its \
handoff.key here with mode 600"
    ))
}

impl HandoffPayload {
    fn mac(&self, key: &[u8]) -> Result<String> {
        let mut unsigned = self.clone();
        unsigned.sig = None;
        let bytes = serde_json::to_vec(&unsigned)
            .map_err(|e| Error::Other(format!("failed to serialize handoff payload: {e}")))?;
        Ok(to_hex(&hmac_sha256(key, &bytes)))
    }

    pub fn new(
        host: String,
        command: Option<String>,
        cwd: Option<String>,
        shell_id: Option<u64>,
        active_tunnels: Vec<HandoffTunnel>,
    ) -> Self {
        let mut random_bytes = [0u8; 16];
        OsRng.fill_bytes(&mut random_bytes);
        let token_hex = random_bytes
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>();

        let timestamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();

        Self {
            version: 1,
            session_token: token_hex,
            host,
            command,
            cwd,
            shell_id,
            active_tunnels,
            timestamp,
            sig: None,
        }
    }

    /// Serializes and encodes payload into a base64url string.
    pub fn encode_token(&self) -> Result<String> {
        self.encode_token_with(&signing_key()?)
    }

    fn encode_token_with(&self, key: &[u8]) -> Result<String> {
        let mut signed = self.clone();
        signed.sig = Some(self.mac(key)?);
        let json_bytes = serde_json::to_vec(&signed)
            .map_err(|e| Error::Other(format!("failed to serialize handoff payload: {e}")))?;
        Ok(base64ct::Base64UrlUnpadded::encode_string(&json_bytes))
    }

    /// Generates a full `termaxal://handoff?token=...` URI.
    pub fn to_uri(&self) -> Result<String> {
        let token = self.encode_token()?;
        Ok(format!("{HANDOFF_SCHEME}{token}"))
    }

    /// Decodes and validates a handoff token or URI.
    pub fn decode(raw: &str, max_age_secs: Option<u64>) -> Result<Self> {
        let require = require_signed();
        // Only load the key when enforcing (never creates a key on a
        // verify-only path), and surface config errors instead of hiding them.
        let key = if require {
            Some(existing_signing_key())
        } else {
            None
        };
        let key = match &key {
            Some(Ok(k)) => Ok(k.as_slice()),
            Some(Err(e)) => Err(e.to_string()),
            None => Err(String::new()),
        };
        Self::decode_inner(raw, max_age_secs, require, key)
    }

    #[cfg(test)]
    fn decode_with(
        raw: &str,
        max_age_secs: Option<u64>,
        require: bool,
        key: Option<&[u8]>,
    ) -> Result<Self> {
        Self::decode_inner(
            raw,
            max_age_secs,
            require,
            key.ok_or_else(|| "no signing key available".to_string()),
        )
    }

    /// `key` is `Err(reason)` when enforcement needs a key but none could be
    /// loaded; the reason is only reported for tokens that are signed.
    fn decode_inner(
        raw: &str,
        max_age_secs: Option<u64>,
        require: bool,
        key: std::result::Result<&[u8], String>,
    ) -> Result<Self> {
        let token = if let Some(stripped) = raw.strip_prefix(HANDOFF_SCHEME) {
            stripped
        } else if let Some(stripped) = raw.strip_prefix("termaxal://handoff?token=") {
            stripped
        } else {
            raw.trim()
        };

        if token.len() > MAX_TOKEN_LEN {
            return Err(Error::InvalidParams("handoff token too large".into()));
        }
        let mut buf = vec![0u8; token.len() * 2 + 16];
        let decoded = base64ct::Base64UrlUnpadded::decode(token, &mut buf)
            .map_err(|e| Error::InvalidParams(format!("invalid base64 handoff token: {e}")))?;

        let mut payload: HandoffPayload = serde_json::from_slice(decoded)
            .map_err(|e| Error::InvalidParams(format!("invalid handoff JSON payload: {e}")))?;

        // Integrity. Enforced by default (cross-device use needs a shared
        // TERMAXAL_HANDOFF_SECRET); only TERMAXAL_HANDOFF_REQUIRE_SIGNED=0
        // accepts unsigned tokens, and then a present signature is not checked.
        let sig = payload.sig.take();
        if require {
            let Some(sig) = sig else {
                return Err(err_unsigned());
            };
            let key = key.map_err(|why| {
                if why.is_empty() {
                    err_no_key("no signing key is configured")
                } else {
                    err_no_key(&why)
                }
            })?;
            if !ct_eq(sig.as_bytes(), payload.mac(key)?.as_bytes()) {
                return Err(err_mismatch());
            }
        }

        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();

        if payload.timestamp > now.saturating_add(MAX_FUTURE_SKEW_SECS) {
            return Err(Error::InvalidParams(
                "handoff token timestamp is in the future".into(),
            ));
        }

        let ttl = max_age_secs.unwrap_or(DEFAULT_HANDOFF_TTL_SECS);
        if now.saturating_sub(payload.timestamp) > ttl {
            return Err(Error::InvalidParams(format!(
                "handoff session expired (age: {}s, ttl: {}s)",
                now.saturating_sub(payload.timestamp),
                ttl
            )));
        }

        Ok(payload)
    }
}

use base64ct::Encoding;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_handoff_roundtrip() {
        let payload = HandoffPayload::new(
            "gpu-cluster-01".to_string(),
            Some("htop".to_string()),
            Some("/workspace/app".to_string()),
            Some(42),
            vec![HandoffTunnel {
                kind: "local".to_string(),
                remote_host: "localhost".to_string(),
                remote_port: 8188,
                local_port: 8188,
            }],
        );

        let uri = format!(
            "{HANDOFF_SCHEME}{}",
            payload.encode_token_with(b"k").unwrap()
        );
        assert!(uri.starts_with(HANDOFF_SCHEME));

        let recovered = HandoffPayload::decode_with(&uri, Some(60), false, None).expect("decode");
        assert_eq!(recovered.host, "gpu-cluster-01");
        assert_eq!(recovered.command.as_deref(), Some("htop"));
        assert_eq!(recovered.cwd.as_deref(), Some("/workspace/app"));
        assert_eq!(recovered.shell_id, Some(42));
        assert_eq!(recovered.active_tunnels.len(), 1);
        assert_eq!(recovered.active_tunnels[0].remote_port, 8188);
    }

    #[test]
    fn test_handoff_expiration() {
        let mut payload = HandoffPayload::new("server".to_string(), None, None, None, vec![]);
        // Fake old timestamp (2 hours ago)
        payload.timestamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs()
            - 7200;

        let token = payload.encode_token_with(b"k").unwrap();
        // Max age 1 hour (3600s) -> should fail
        let res = HandoffPayload::decode_with(&token, Some(3600), false, None);
        assert!(res.is_err());
    }

    #[test]
    fn test_handoff_bare_token_and_whitespace_decode() {
        let payload = HandoffPayload::new("h".into(), None, None, None, vec![]);
        let token = payload.encode_token_with(b"k").unwrap();
        let padded = format!("  {token}\n");
        let back = HandoffPayload::decode_with(&padded, None, false, None).unwrap();
        assert_eq!(back, payload);
    }

    #[test]
    fn test_handoff_rejects_garbage() {
        assert!(HandoffPayload::decode_with("!!not base64!!", None, false, None).is_err());
        // Valid base64url, but not a JSON payload.
        let tok = base64ct::Base64UrlUnpadded::encode_string(b"hello");
        let err = HandoffPayload::decode_with(&tok, None, false, None).unwrap_err();
        assert!(err.to_string().contains("invalid handoff JSON payload"));
        assert!(HandoffPayload::decode_with("", None, false, None).is_err());
    }

    #[test]
    fn test_handoff_default_ttl_applies() {
        let mut payload = HandoffPayload::new("h".into(), None, None, None, vec![]);
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs();
        payload.timestamp = now - (DEFAULT_HANDOFF_TTL_SECS + 100);
        assert!(
            HandoffPayload::decode_with(
                &payload.encode_token_with(b"k").unwrap(),
                None,
                false,
                None
            )
            .is_err()
        );
        payload.timestamp = now - 3600;
        assert!(
            HandoffPayload::decode_with(
                &payload.encode_token_with(b"k").unwrap(),
                None,
                false,
                None
            )
            .is_ok()
        );
    }

    #[test]
    fn test_handoff_session_tokens_are_unique_32_hex() {
        let a = HandoffPayload::new("h".into(), None, None, None, vec![]);
        let b = HandoffPayload::new("h".into(), None, None, None, vec![]);
        assert_eq!(a.session_token.len(), 32);
        assert!(a.session_token.chars().all(|c| c.is_ascii_hexdigit()));
        assert_ne!(a.session_token, b.session_token);
        assert_eq!(a.version, 1);
    }

    #[test]
    fn hmac_sha256_rfc4231_case2() {
        let mac = hmac_sha256(b"Jefe", b"what do ya want for nothing?");
        assert_eq!(
            to_hex(&mac),
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
        );
    }

    #[test]
    fn test_handoff_future_timestamp_rejected() {
        let mut p = HandoffPayload::new("h".into(), None, None, None, vec![]);
        p.timestamp = u64::MAX;
        assert!(
            HandoffPayload::decode_with(&p.encode_token_with(b"k").unwrap(), None, false, None)
                .is_err()
        );
    }

    #[test]
    fn test_handoff_signature_enforcement() {
        let key = b"0123456789abcdef-test-secret";
        let p = HandoffPayload::new("good".into(), Some("ls".into()), None, None, vec![]);
        let tok = p.encode_token_with(key).unwrap();
        let dec = |t: &str, req, k: &[u8]| HandoffPayload::decode_with(t, None, req, Some(k));
        assert_eq!(dec(&tok, true, key).unwrap(), p);

        // Tampered host with original sig.
        let mut buf = vec![0u8; tok.len() * 2];
        let raw = base64ct::Base64UrlUnpadded::decode(&tok, &mut buf).unwrap();
        let mut v: serde_json::Value = serde_json::from_slice(raw).unwrap();
        v["host"] = "evil".into();
        let enc = |v: &serde_json::Value| {
            base64ct::Base64UrlUnpadded::encode_string(&serde_json::to_vec(v).unwrap())
        };
        assert!(dec(&enc(&v), true, key).is_err());
        // Unsigned token.
        v.as_object_mut().unwrap().remove("sig");
        assert!(dec(&enc(&v), true, key).is_err());
        // Different secret.
        assert!(dec(&tok, true, b"another-secret-0123456789").is_err());
        // Enforcement off: unsigned accepted (legacy interop).
        assert!(dec(&enc(&v), false, key).is_ok());
        // Enforcement on but no key available: fail closed.
        assert!(HandoffPayload::decode_with(&tok, None, true, None).is_err());
    }

    #[test]
    fn test_handoff_error_messages_are_actionable() {
        let key = b"0123456789abcdef-test-secret";
        let p = HandoffPayload::new("h".into(), None, None, None, vec![]);
        let signed = p.encode_token_with(key).unwrap();
        let msg = |r: Result<HandoffPayload>| r.unwrap_err().to_string();

        // Unsigned token.
        let unsigned = base64ct::Base64UrlUnpadded::encode_string(&serde_json::to_vec(&p).unwrap());
        let m = msg(HandoffPayload::decode_with(
            &unsigned,
            None,
            true,
            Some(key),
        ));
        assert!(m.contains("unsigned"), "{m}");
        assert!(m.contains("TERMAXAL_HANDOFF_REQUIRE_SIGNED=0"), "{m}");
        assert!(
            m.contains("disables signature verification entirely"),
            "{m}"
        );
        // Unsigned is reported even when no key exists.
        let m = msg(HandoffPayload::decode_with(&unsigned, None, true, None));
        assert!(m.contains("unsigned"), "{m}");

        // Wrong secret.
        let m = msg(HandoffPayload::decode_with(
            &signed,
            None,
            true,
            Some(b"another-secret-0123456789"),
        ));
        assert!(m.contains("does not match"), "{m}");
        assert!(m.contains("TERMAXAL_HANDOFF_SECRET"), "{m}");
        assert!(!m.contains("REQUIRE_SIGNED"), "{m}");

        // No key.
        let m = msg(HandoffPayload::decode_with(&signed, None, true, None));
        assert!(m.contains("cannot verify"), "{m}");
        assert!(m.contains("TERMAXAL_HANDOFF_SECRET"), "{m}");
        assert!(!m.contains("REQUIRE_SIGNED"), "{m}");

        // Key load failure detail is preserved.
        let m = msg(HandoffPayload::decode_inner(
            &signed,
            None,
            true,
            Err("handoff.key must not be accessible by group/others".into()),
        ));
        assert!(m.contains("group/others"), "{m}");
        assert!(!m.contains("REQUIRE_SIGNED"), "{m}");
    }

    #[test]
    fn parse_require_signed_default_on_with_explicit_opt_out() {
        for v in [
            None,
            Some(""),
            Some("1"),
            Some("yes"),
            Some("true"),
            Some("off"),
        ] {
            assert!(parse_require_signed(v), "{v:?}");
        }
        for v in ["0", " 0 ", "false", "FALSE", " False "] {
            assert!(!parse_require_signed(Some(v)), "{v:?}");
        }
        // "no" is not an opt-out.
        assert!(parse_require_signed(Some("no")));
    }

    #[test]
    fn hmac_long_key_is_hashed() {
        // RFC 4231 case 6: 131-byte key.
        let key = [0xaau8; 131];
        let mac = hmac_sha256(
            &key,
            b"Test Using Larger Than Block-Size Key - Hash Key First",
        );
        assert_eq!(
            to_hex(&mac),
            "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"
        );
    }

    #[test]
    fn ct_eq_basic() {
        assert!(ct_eq(b"abc", b"abc"));
        assert!(!ct_eq(b"abc", b"abd"));
        assert!(!ct_eq(b"abc", b"ab"));
    }

    #[test]
    fn oversized_token_rejected() {
        let big = "A".repeat(MAX_TOKEN_LEN + 1);
        let err = HandoffPayload::decode_with(&big, None, false, None).unwrap_err();
        assert!(err.to_string().contains("too large"));
    }

    #[test]
    fn secret_validation() {
        use std::ffi::OsStr;
        let d = tempfile::tempdir().unwrap();
        assert!(signing_key_in(Some(OsStr::new("short")), d.path(), true).is_err());
        assert_eq!(
            signing_key_in(Some(OsStr::new("0123456789abcdef")), d.path(), true)
                .unwrap()
                .as_slice(),
            b"0123456789abcdef"
        );
        // Nothing may be written when a secret is supplied.
        assert!(!d.path().join("handoff.key").exists());
        #[cfg(unix)]
        {
            use std::os::unix::ffi::OsStrExt;
            // 8 invalid bytes would lossy-expand past 16 bytes.
            let bad = OsStr::from_bytes(&[0xff; 8]);
            assert!(signing_key_in(Some(bad), d.path(), true).is_err());
        }
    }

    #[test]
    fn key_file_created_private_and_stable() {
        let d = tempfile::tempdir().unwrap();
        let cfg = d.path().join("cfg");
        let k1 = signing_key_in(None, &cfg, true).unwrap();
        assert_eq!(k1.len(), 64);
        let k2 = signing_key_in(None, &cfg, true).unwrap();
        assert_eq!(*k1, *k2);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let m = std::fs::metadata(cfg.join("handoff.key")).unwrap();
            assert_eq!(m.permissions().mode() & 0o777, 0o600);
            let m = std::fs::metadata(&cfg).unwrap();
            assert_eq!(m.permissions().mode() & 0o077, 0);
        }
        // No leftover temp files.
        assert_eq!(std::fs::read_dir(&cfg).unwrap().count(), 1);
    }

    #[test]
    fn verify_only_never_creates_key() {
        let d = tempfile::tempdir().unwrap();
        let cfg = d.path().join("cfg");
        assert!(signing_key_in(None, &cfg, false).is_err());
        assert!(!cfg.exists());
        let k = signing_key_in(None, &cfg, true).unwrap();
        assert_eq!(*signing_key_in(None, &cfg, false).unwrap(), *k);
    }

    #[test]
    fn short_or_empty_key_file_rejected() {
        let d = tempfile::tempdir().unwrap();
        crate::paths::ensure_private_dir(d.path()).unwrap();
        let p = d.path().join("handoff.key");
        for content in ["", "abc\n"] {
            std::fs::write(&p, content).unwrap();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o600)).unwrap();
            }
            assert!(signing_key_in(None, d.path(), true).is_err());
        }
    }

    #[cfg(unix)]
    #[test]
    fn loose_perms_and_symlink_key_file_rejected() {
        use std::os::unix::fs::PermissionsExt;
        let d = tempfile::tempdir().unwrap();
        crate::paths::ensure_private_dir(d.path()).unwrap();
        let p = d.path().join("handoff.key");
        std::fs::write(&p, "a".repeat(64)).unwrap();
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert!(signing_key_in(None, d.path(), true).is_err());
        std::fs::remove_file(&p).unwrap();
        let target = d.path().join("real");
        std::fs::write(&target, "a".repeat(64)).unwrap();
        std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o600)).unwrap();
        std::os::unix::fs::symlink(&target, &p).unwrap();
        assert!(signing_key_in(None, d.path(), true).is_err());
    }

    #[test]
    fn encode_token_and_uri_use_key_and_verify() {
        let d = tempfile::tempdir().unwrap();
        let key = signing_key_in(None, d.path(), true).unwrap();
        let p = HandoffPayload::new("h".into(), None, None, None, vec![]);
        let uri = format!("{HANDOFF_SCHEME}{}", p.encode_token_with(&key).unwrap());
        let back = HandoffPayload::decode_with(&uri, None, true, Some(&key)).unwrap();
        assert_eq!(back, p);
    }
}
