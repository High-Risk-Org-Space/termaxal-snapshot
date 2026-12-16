// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

//! Signed release manifests: the trust root of the self-updater.
//!
//! Same model as minisign / Tauri / Sparkle EdDSA: the release host signs one
//! small JSON document listing every artifact (platform, size, SHA-256) with an
//! offline Ed25519 key, and clients only trust keys compiled into them. The
//! transport (Tailnet HTTP server, GitHub release, a USB stick) is therefore
//! untrusted: a tampered manifest fails the signature check, a tampered or
//! swapped binary fails the hash check, and an old-but-validly-signed manifest
//! is refused by the no-downgrade rule in [`compare_release`].
//!
//! Wire format (`dist/manifest.json` + `dist/manifest.sig`, or inline as
//! `signed_manifest` in the server's `/api/latest`):
//! ```json
//! { "payload": "<base64 of manifest.json bytes>", "key_id": "<16 hex>", "signature": "<base64>" }
//! ```
//! The signature covers `SIG_CONTEXT || payload` (domain separation, so a
//! signature over anything else can never be replayed as a manifest).
//! The Dart client (apps/termaxal_gui/lib/services/update_service.dart) must
//! implement exactly the same checks and carry the same `TRUSTED_KEYS`.

use std::cmp::Ordering;

use anyhow::{Context, Result, anyhow, bail};
use base64ct::{Base64, Encoding};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub const SIG_CONTEXT: &[u8] = b"termaxal-update-manifest-v1\n";
pub const SCHEMA: u32 = 1;
pub const PRODUCT: &str = "termaxal";

/// Release-signing public keys (base64, 32 bytes) this build trusts.
/// Rotation: ship the next key here one release *before* signing with it, and
/// drop the old key only once every install has moved past that release.
/// Keep in sync with `UpdateService.trustedKeys` in the Dart client.
pub const TRUSTED_KEYS: &[&str] = &["9uVgnoA8yZoWwmshGHwgATM6t1buj9hDelTKDWUNF8k="];

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Artifact {
    pub name: String,
    /// `std::env::consts::OS` naming: linux / windows / macos / android.
    pub os: String,
    /// `std::env::consts::ARCH` naming: x86_64 / aarch64.
    pub arch: String,
    /// appimage | cli | bundle | apk
    pub kind: String,
    pub size: u64,
    pub sha256: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Manifest {
    pub schema: u32,
    pub product: String,
    pub version: String,
    /// Commit count of the release build (orders builds of the same semver).
    pub build: u64,
    pub commit: String,
    pub channel: String,
    /// Unix seconds when the manifest was signed (informational).
    pub issued_at: u64,
    pub artifacts: Vec<Artifact>,
}

impl Manifest {
    pub fn find(&self, os: &str, arch: &str, kind: &str) -> Option<&Artifact> {
        self.artifacts
            .iter()
            .find(|a| a.os == os && a.arch == arch && a.kind == kind)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SignedManifest {
    pub payload: String,
    pub key_id: String,
    pub signature: String,
}

/// First 8 bytes of SHA-256(public key), hex: lets clients pick the right key.
pub fn key_id(vk: &VerifyingKey) -> String {
    let d = Sha256::digest(vk.as_bytes());
    d[..8].iter().map(|b| format!("{b:02x}")).collect()
}

pub fn decode_public_key(b64: &str) -> Result<VerifyingKey> {
    let bytes = Base64::decode_vec(b64.trim()).map_err(|_| anyhow!("invalid base64 public key"))?;
    let arr: [u8; 32] = bytes
        .try_into()
        .map_err(|_| anyhow!("public key must be 32 bytes"))?;
    VerifyingKey::from_bytes(&arr).map_err(|e| anyhow!("invalid Ed25519 public key: {e}"))
}

pub fn trusted_keys() -> Vec<VerifyingKey> {
    #[allow(unused_mut)]
    let mut keys: Vec<VerifyingKey> = TRUSTED_KEYS
        .iter()
        .filter_map(|k| decode_public_key(k).ok())
        .collect();
    // Debug builds only: end-to-end tests sign with a throwaway key instead of
    // the production one. Compiled out of release builds entirely.
    #[cfg(debug_assertions)]
    if let Ok(k) = std::env::var("TERMAXAL_UPDATE_TEST_KEY")
        && let Ok(vk) = decode_public_key(&k)
    {
        keys.push(vk);
    }
    keys
}

fn signed_message(payload: &[u8]) -> Vec<u8> {
    let mut msg = Vec::with_capacity(SIG_CONTEXT.len() + payload.len());
    msg.extend_from_slice(SIG_CONTEXT);
    msg.extend_from_slice(payload);
    msg
}

impl SignedManifest {
    pub fn sign(payload: &[u8], sk: &SigningKey) -> Self {
        let sig = sk.sign(&signed_message(payload));
        Self {
            payload: Base64::encode_string(payload),
            key_id: key_id(&sk.verifying_key()),
            signature: Base64::encode_string(&sig.to_bytes()),
        }
    }

    /// Verify against the keys compiled into this binary.
    pub fn verify(&self) -> Result<Manifest> {
        self.verify_with(&trusted_keys())
    }

    pub fn verify_with(&self, keys: &[VerifyingKey]) -> Result<Manifest> {
        let vk = keys
            .iter()
            .find(|k| key_id(k).eq_ignore_ascii_case(self.key_id.trim()))
            .ok_or_else(|| {
                anyhow!(
                    "manifest is signed by key {} which this build does not trust",
                    self.key_id
                )
            })?;
        let payload = Base64::decode_vec(self.payload.trim())
            .map_err(|_| anyhow!("manifest payload is not valid base64"))?;
        let sig_bytes = Base64::decode_vec(self.signature.trim())
            .map_err(|_| anyhow!("manifest signature is not valid base64"))?;
        let sig_arr: [u8; 64] = sig_bytes
            .try_into()
            .map_err(|_| anyhow!("manifest signature must be 64 bytes"))?;
        vk.verify_strict(&signed_message(&payload), &Signature::from_bytes(&sig_arr))
            .map_err(|_| anyhow!("manifest signature verification FAILED (tampered or forged)"))?;

        let m: Manifest =
            serde_json::from_slice(&payload).context("signed manifest is not valid JSON")?;
        validate(&m)?;
        Ok(m)
    }
}

/// Structural checks on a signature-verified manifest (defence in depth: a
/// leaked-but-valid signer still cannot make clients write outside their dir).
fn validate(m: &Manifest) -> Result<()> {
    if m.schema != SCHEMA {
        bail!(
            "unsupported manifest schema {} (this build understands {SCHEMA})",
            m.schema
        );
    }
    if m.product != PRODUCT {
        bail!("manifest is for product {:?}, not {PRODUCT}", m.product);
    }
    for a in &m.artifacts {
        if !is_safe_name(&a.name) {
            bail!("manifest lists an unsafe artifact name {:?}", a.name);
        }
        if a.sha256.len() != 64 || !a.sha256.bytes().all(|b| b.is_ascii_hexdigit()) {
            bail!("artifact {} has a malformed sha256", a.name);
        }
    }
    Ok(())
}

/// A bare file name: no separators, no traversal, no hidden files.
pub fn is_safe_name(name: &str) -> bool {
    !name.is_empty()
        && !name.starts_with('.')
        && !name.contains(['/', '\\', ':', '\0'])
        && name != ".."
}

fn parse_semver(v: &str) -> ((u64, u64, u64), Option<String>) {
    let v = v.trim().trim_start_matches(['v', 'V']);
    let v = v.split('+').next().unwrap_or(v);
    let (main, pre) = match v.split_once('-') {
        Some((m, p)) => (m, Some(p.to_string())),
        None => (v, None),
    };
    let mut n = main.split('.').map(|s| s.parse::<u64>().unwrap_or(0));
    (
        (
            n.next().unwrap_or(0),
            n.next().unwrap_or(0),
            n.next().unwrap_or(0),
        ),
        pre,
    )
}

fn cmp_pre(a: &str, b: &str) -> Ordering {
    // "pre10" vs "pre9": compare the trailing number when the prefixes match.
    let split = |s: &str| {
        let i = s.trim_end_matches(|c: char| c.is_ascii_digit()).len();
        (s[..i].to_string(), s[i..].parse::<u64>().ok())
    };
    match (split(a), split(b)) {
        ((pa, Some(na)), (pb, Some(nb))) if pa == pb => na.cmp(&nb),
        _ => a.cmp(b),
    }
}

pub fn cmp_semver(a: &str, b: &str) -> Ordering {
    let (an, ap) = parse_semver(a);
    let (bn, bp) = parse_semver(b);
    an.cmp(&bn).then_with(|| match (ap, bp) {
        (None, None) => Ordering::Equal,
        (None, Some(_)) => Ordering::Greater, // 0.1.1 > 0.1.1-pre6
        (Some(_), None) => Ordering::Less,
        (Some(x), Some(y)) => cmp_pre(&x, &y),
    })
}

/// Orders a release against the running build: semver first, then the build
/// number (so a rebuild of the same version on a newer commit is an update).
pub fn compare_release(
    rel_version: &str,
    rel_build: u64,
    cur_version: &str,
    cur_build: u64,
) -> Ordering {
    cmp_semver(rel_version, cur_version).then(rel_build.cmp(&cur_build))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(seed: u8) -> SigningKey {
        SigningKey::from_bytes(&[seed; 32])
    }

    fn sample() -> Manifest {
        Manifest {
            schema: SCHEMA,
            product: PRODUCT.into(),
            version: "0.1.11".into(),
            build: 70,
            commit: "abc1234".into(),
            channel: "prerelease".into(),
            issued_at: 1,
            artifacts: vec![Artifact {
                name: "Termaxal-x86_64.AppImage".into(),
                os: "linux".into(),
                arch: "x86_64".into(),
                kind: "appimage".into(),
                size: 3,
                sha256: "a".repeat(64),
            }],
        }
    }

    #[test]
    fn sign_verify_roundtrip() {
        let sk = key(7);
        let payload = serde_json::to_vec(&sample()).unwrap();
        let signed = SignedManifest::sign(&payload, &sk);
        let m = signed.verify_with(&[sk.verifying_key()]).unwrap();
        assert_eq!(m, sample());
        assert!(m.find("linux", "x86_64", "appimage").is_some());
        assert!(m.find("windows", "x86_64", "bundle").is_none());
    }

    #[test]
    fn rejects_tamper_and_unknown_key() {
        let sk = key(7);
        let payload = serde_json::to_vec(&sample()).unwrap();
        let signed = SignedManifest::sign(&payload, &sk);

        // Payload swapped for a different (unsigned) manifest.
        let mut evil = sample();
        evil.artifacts[0].sha256 = "b".repeat(64);
        let mut t = signed.clone();
        t.payload = Base64::encode_string(&serde_json::to_vec(&evil).unwrap());
        assert!(t.verify_with(&[sk.verifying_key()]).is_err());

        // Valid signature, but by a key the client does not trust.
        let other = SignedManifest::sign(&payload, &key(9));
        assert!(other.verify_with(&[sk.verifying_key()]).is_err());
        // Claiming the trusted key id does not help.
        let mut spoof = other.clone();
        spoof.key_id = signed.key_id.clone();
        assert!(spoof.verify_with(&[sk.verifying_key()]).is_err());
    }

    #[test]
    fn rejects_unsafe_names_even_if_signed() {
        let sk = key(7);
        let mut m = sample();
        m.artifacts[0].name = "../../bin/sh".into();
        let signed = SignedManifest::sign(&serde_json::to_vec(&m).unwrap(), &sk);
        assert!(signed.verify_with(&[sk.verifying_key()]).is_err());
    }

    #[test]
    fn signature_vector_matches_dart_client() {
        // Shared test vector with apps/termaxal_gui/test/update_manifest_test.dart.
        let sk = key(1);
        let signed = SignedManifest::sign(b"{\"hello\":\"termaxal\"}", &sk);
        assert_eq!(
            Base64::encode_string(sk.verifying_key().as_bytes()),
            "iojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1w="
        );
        assert_eq!(signed.key_id, VECTOR_KEY_ID);
        assert_eq!(signed.signature, VECTOR_SIG);
    }
    const VECTOR_KEY_ID: &str = "34750f98bd59fcfc";
    const VECTOR_SIG: &str =
        "DAZzZIYMgx/Co+lRuKkgrNa5puIWjBgAFRzhuXIjK+MIOXDcwWUOUVl6+PU6ZYB5oRpToRa5ywqDuIkxMlJhCg==";

    #[test]
    fn release_ordering() {
        assert_eq!(
            compare_release("0.1.11", 1, "0.1.10", 99),
            Ordering::Greater
        );
        assert_eq!(
            compare_release("0.1.10", 70, "0.1.10", 64),
            Ordering::Greater
        );
        assert_eq!(compare_release("0.1.10", 64, "0.1.10", 64), Ordering::Equal);
        assert_eq!(compare_release("0.1.9", 999, "0.1.10", 1), Ordering::Less);
        assert_eq!(cmp_semver("0.1.0", "0.1.0-pre6"), Ordering::Greater);
        assert_eq!(cmp_semver("0.1.0-pre10", "0.1.0-pre9"), Ordering::Greater);
        assert_eq!(cmp_semver("v0.2.0", "0.1.99"), Ordering::Greater);
    }
}
