// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

//! Release-host side of the updater: `termaxal release keygen | sign`.
//!
//! The signing key never leaves the build host: it lives at
//! `<config_dir>/release-signing.key` (0600), outside the repository, and is
//! never given to CI. Artifacts built elsewhere (the manual Windows/macOS
//! workflow) are downloaded into `dist/` and signed here.

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, anyhow, bail};
use base64ct::{Base64, Encoding};
use clap::{Args, Subcommand};
use ed25519_dalek::SigningKey;
use sha2::{Digest, Sha256};

use super::manifest::{self, Artifact, Manifest, SignedManifest};

#[derive(Subcommand, Debug, Clone)]
pub enum ReleaseCmd {
    /// Create the release signing key (once per release host; back it up).
    Keygen {
        /// Key file (default: <config dir>/release-signing.key).
        #[arg(long, env = "TERMAXAL_RELEASE_KEY")]
        key: Option<PathBuf>,
    },
    /// Write dist/manifest.json + dist/manifest.sig covering every artifact in dist/.
    Sign(SignArgs),
}

#[derive(Args, Debug, Clone)]
pub struct SignArgs {
    #[arg(long, default_value = "dist")]
    pub dist: PathBuf,
    #[arg(long, env = "TERMAXAL_RELEASE_KEY")]
    pub key: Option<PathBuf>,
    /// Semver of the release (default: TERMAXAL_VERSION, else this binary's version).
    #[arg(long, env = "TERMAXAL_VERSION")]
    pub version: Option<String>,
    /// Build number = commit count (scripts/version_info.sh).
    #[arg(long, env = "TERMAXAL_BUILD_NUMBER")]
    pub build: Option<u64>,
    #[arg(long, env = "TERMAXAL_COMMIT")]
    pub commit: Option<String>,
    #[arg(long, default_value = "prerelease")]
    pub channel: String,
    /// Allow signing a build made from uncommitted changes.
    #[arg(long)]
    pub allow_dirty: bool,
}

pub fn default_key_path() -> PathBuf {
    termaxal_core::paths::config_dir().join("release-signing.key")
}

pub fn run(cmd: ReleaseCmd) -> Result<()> {
    match cmd {
        ReleaseCmd::Keygen { key } => keygen(&key.unwrap_or_else(default_key_path)),
        ReleaseCmd::Sign(a) => sign(a),
    }
}

fn keygen(path: &Path) -> Result<()> {
    if path.exists() {
        bail!(
            "{} already exists; refusing to overwrite a release key (clients trust it).",
            path.display()
        );
    }
    let mut seed = [0u8; 32];
    getrandom::fill(&mut seed).map_err(|e| anyhow!("OS RNG failed: {e}"))?;
    let sk = SigningKey::from_bytes(&seed);
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir)?;
    }
    write_private(
        path,
        format!("{}\n", Base64::encode_string(&seed)).as_bytes(),
    )?;
    let pk = Base64::encode_string(sk.verifying_key().as_bytes());
    println!(
        "Release signing key written to {} (back it up offline).",
        path.display()
    );
    println!("key id:     {}", manifest::key_id(&sk.verifying_key()));
    println!("public key: {pk}");
    println!("Add the public key to TRUSTED_KEYS in crates/termaxal-cli/src/update/manifest.rs");
    println!(
        "and UpdateService.trustedKeys in apps/termaxal_gui/lib/services/update_service.dart."
    );
    Ok(())
}

#[cfg(unix)]
fn write_private(path: &Path, data: &[u8]) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let mut f = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)?;
    f.write_all(data)?;
    Ok(())
}

#[cfg(not(unix))]
fn write_private(path: &Path, data: &[u8]) -> Result<()> {
    // %APPDATA% is already per-user (owner + SYSTEM + Administrators only).
    use std::io::Write;
    let mut f = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(path)?;
    f.write_all(data)?;
    Ok(())
}

pub fn load_key(path: &Path) -> Result<SigningKey> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(path)
            .with_context(|| {
                format!(
                    "no release key at {} (run `termaxal release keygen`)",
                    path.display()
                )
            })?
            .permissions()
            .mode();
        if mode & 0o077 != 0 {
            bail!(
                "{} is readable by other users (mode {:o}); chmod 600 it",
                path.display(),
                mode & 0o777
            );
        }
    }
    let text = fs::read_to_string(path)
        .with_context(|| format!("cannot read release key {}", path.display()))?;
    let seed = Base64::decode_vec(text.trim()).map_err(|_| anyhow!("release key is not base64"))?;
    let seed: [u8; 32] = seed
        .try_into()
        .map_err(|_| anyhow!("release key must be a 32-byte Ed25519 seed"))?;
    Ok(SigningKey::from_bytes(&seed))
}

/// Maps a dist/ file name to (os, arch, kind). Naming convention:
/// `Termaxal-x86_64.AppImage`, `termaxal-linux-x86_64`, `termaxal-windows-x86_64.exe`,
/// `termaxal-gui-windows-x64.zip`, `termaxal-macos-arm64`,
/// `termaxal-gui-macos-arm64.app.tar.gz`, `termaxal-gui-android.apk`.
pub fn classify(name: &str) -> Option<(&'static str, &'static str, &'static str)> {
    let l = name.to_ascii_lowercase();
    if !l.starts_with("termaxal") {
        return None;
    }
    let arch = if l.contains("arm64") || l.contains("aarch64") {
        "aarch64"
    } else if l.contains("x86_64") || l.contains("x64") || l.contains("amd64") {
        "x86_64"
    } else {
        ""
    };
    if l.ends_with(".appimage") {
        return Some(("linux", or(arch, "x86_64"), "appimage"));
    }
    if l.ends_with(".apk") {
        return Some(("android", or(arch, "aarch64"), "apk"));
    }
    let os = if l.contains("windows") || l.ends_with(".exe") {
        "windows"
    } else if l.contains("macos") || l.contains("darwin") {
        "macos"
    } else if l.contains("linux") {
        "linux"
    } else {
        return None;
    };
    if arch.is_empty() {
        return None;
    }
    if l.ends_with(".zip") || l.ends_with(".app.tar.gz") {
        return Some((os, arch, "bundle"));
    }
    if l.ends_with(".tar.gz") || l.contains(".sha256") || l.ends_with(".sig") {
        return None;
    }
    if l.ends_with(".exe") || !l.contains('.') {
        return Some((os, arch, "cli"));
    }
    None
}

fn or<'a>(a: &'a str, b: &'a str) -> &'a str {
    if a.is_empty() { b } else { a }
}

fn sha256_file(path: &Path) -> Result<String> {
    use std::io::Read;
    let mut f = fs::File::open(path)?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 1 << 16];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Ok(format!("{:x}", h.finalize()))
}

pub fn build_manifest(
    dist: &Path,
    version: &str,
    build: u64,
    commit: &str,
    channel: &str,
) -> Result<Manifest> {
    let mut artifacts = Vec::new();
    let mut entries: Vec<_> = fs::read_dir(dist)
        .with_context(|| format!("cannot read {}", dist.display()))?
        .flatten()
        .collect();
    entries.sort_by_key(|e| e.file_name());
    for e in entries {
        let name = e.file_name().to_string_lossy().to_string();
        if !e.path().is_file() || !manifest::is_safe_name(&name) {
            continue;
        }
        let Some((os, arch, kind)) = classify(&name) else {
            continue;
        };
        if artifacts
            .iter()
            .any(|a: &Artifact| a.os == os && a.arch == arch && a.kind == kind)
        {
            bail!(
                "two artifacts in {} map to {os}/{arch}/{kind}; keep one",
                dist.display()
            );
        }
        artifacts.push(Artifact {
            name: name.clone(),
            os: os.into(),
            arch: arch.into(),
            kind: kind.into(),
            size: e.metadata()?.len(),
            sha256: sha256_file(&e.path())?,
        });
    }
    if artifacts.is_empty() {
        bail!("no Termaxal release artifacts found in {}", dist.display());
    }
    Ok(Manifest {
        schema: manifest::SCHEMA,
        product: manifest::PRODUCT.into(),
        version: version.trim_start_matches('v').to_string(),
        build,
        commit: commit.to_string(),
        channel: channel.to_string(),
        issued_at: std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0),
        artifacts,
    })
}

fn sign(a: SignArgs) -> Result<()> {
    let key_path = a.key.clone().unwrap_or_else(default_key_path);
    let sk = load_key(&key_path)?;
    let version = a
        .version
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| env!("CARGO_PKG_VERSION").to_string());
    let build = a.build.ok_or_else(|| {
        anyhow!("build number missing: source scripts/version_info.sh or pass --build")
    })?;
    let commit = a.commit.unwrap_or_else(|| "unknown".into());
    if commit.ends_with("-dirty") && !a.allow_dirty {
        bail!("refusing to sign a -dirty build ({commit}); commit first or pass --allow-dirty");
    }

    let m = build_manifest(&a.dist, &version, build, &commit, &a.channel)?;
    let payload = serde_json::to_vec_pretty(&m)?;
    let signed = SignedManifest::sign(&payload, &sk);
    // Self-check with the keys *this* binary trusts: a key that clients don't
    // know would make every client refuse the release.
    if let Err(e) = signed.verify() {
        bail!("signed manifest does not verify with this build's TRUSTED_KEYS: {e}");
    }

    fs::write(a.dist.join("manifest.json"), &payload)?;
    let sig = serde_json::json!({ "key_id": signed.key_id, "signature": signed.signature });
    fs::write(
        a.dist.join("manifest.sig"),
        serde_json::to_vec_pretty(&sig)?,
    )?;
    println!(
        "Signed manifest v{}+{} ({}) with key {}:",
        m.version, m.build, m.commit, signed.key_id
    );
    for art in &m.artifacts {
        println!(
            "  {:<40} {}/{}/{}  {}",
            art.name,
            art.os,
            art.arch,
            art.kind,
            &art.sha256[..16]
        );
    }
    Ok(())
}

/// Reads `manifest.json` + `manifest.sig` from a directory into the wire form.
pub fn read_signed(dir: &Path) -> Option<SignedManifest> {
    let payload = fs::read(dir.join("manifest.json")).ok()?;
    let sig: serde_json::Value =
        serde_json::from_slice(&fs::read(dir.join("manifest.sig")).ok()?).ok()?;
    Some(SignedManifest {
        payload: Base64::encode_string(&payload),
        key_id: sig.get("key_id")?.as_str()?.to_string(),
        signature: sig.get("signature")?.as_str()?.to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classify_names() {
        assert_eq!(
            classify("Termaxal-x86_64.AppImage"),
            Some(("linux", "x86_64", "appimage"))
        );
        assert_eq!(
            classify("termaxal-linux-x86_64"),
            Some(("linux", "x86_64", "cli"))
        );
        assert_eq!(
            classify("termaxal-windows-x86_64.exe"),
            Some(("windows", "x86_64", "cli"))
        );
        assert_eq!(
            classify("termaxal-gui-windows-x64.zip"),
            Some(("windows", "x86_64", "bundle"))
        );
        assert_eq!(
            classify("termaxal-macos-arm64"),
            Some(("macos", "aarch64", "cli"))
        );
        assert_eq!(
            classify("termaxal-gui-macos-arm64.app.tar.gz"),
            Some(("macos", "aarch64", "bundle"))
        );
        assert_eq!(
            classify("termaxal-gui-android.apk"),
            Some(("android", "aarch64", "apk"))
        );
        assert_eq!(classify("Termaxal-x86_64.AppImage.sha256"), None);
        assert_eq!(classify("Termaxal-x86_64.AppImage.sig"), None);
        assert_eq!(classify("SHA256SUMS"), None);
        assert_eq!(classify("manifest.json"), None);
        assert_eq!(classify("other-tool-linux-x86_64"), None);
    }

    #[test]
    fn sign_dist_roundtrip() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("Termaxal-x86_64.AppImage"), b"elf").unwrap();
        fs::write(dir.path().join("termaxal-gui-android.apk"), b"zip").unwrap();
        fs::write(dir.path().join("notes.txt"), b"x").unwrap();
        let m = build_manifest(dir.path(), "v0.1.11", 70, "abc", "prerelease").unwrap();
        assert_eq!(m.version, "0.1.11");
        assert_eq!(m.artifacts.len(), 2);
        let sk = SigningKey::from_bytes(&[3; 32]);
        let signed = SignedManifest::sign(&serde_json::to_vec(&m).unwrap(), &sk);
        assert_eq!(signed.verify_with(&[sk.verifying_key()]).unwrap(), m);
    }

    #[test]
    fn build_manifest_rejects_empty_and_duplicates() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("notes.txt"), b"x").unwrap();
        assert!(build_manifest(dir.path(), "1.0.0", 1, "c", "stable").is_err());
        fs::write(dir.path().join("termaxal-linux-x86_64"), b"a").unwrap();
        fs::write(dir.path().join("termaxal-linux-amd64"), b"b").unwrap();
        let err = build_manifest(dir.path(), "1.0.0", 1, "c", "stable").unwrap_err();
        assert!(err.to_string().contains("keep one"), "{err}");
        assert!(build_manifest(&dir.path().join("missing"), "1.0.0", 1, "c", "s").is_err());
    }

    #[test]
    fn build_manifest_hashes_and_sizes() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("termaxal-linux-x86_64"), b"abc").unwrap();
        let m = build_manifest(dir.path(), "v2.0.0", 5, "deadbeef", "stable").unwrap();
        let a = &m.artifacts[0];
        assert_eq!(a.size, 3);
        assert_eq!(
            a.sha256,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        assert_eq!(
            (m.build, m.commit.as_str(), m.channel.as_str()),
            (5, "deadbeef", "stable")
        );
    }

    #[test]
    fn read_signed_roundtrip_and_missing() {
        let dir = tempfile::tempdir().unwrap();
        assert!(read_signed(dir.path()).is_none());
        fs::write(dir.path().join("manifest.json"), b"{}").unwrap();
        assert!(read_signed(dir.path()).is_none());
        fs::write(
            dir.path().join("manifest.sig"),
            br#"{"key_id":"k","signature":"s"}"#,
        )
        .unwrap();
        let s = read_signed(dir.path()).unwrap();
        assert_eq!(s.key_id, "k");
        assert_eq!(s.signature, "s");
        assert_eq!(Base64::decode_vec(&s.payload).unwrap(), b"{}");
        fs::write(dir.path().join("manifest.sig"), br#"{"key_id":"k"}"#).unwrap();
        assert!(read_signed(dir.path()).is_none());
    }

    #[cfg(unix)]
    #[test]
    fn load_key_validates_mode_and_content() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("key");
        assert!(load_key(&p).is_err());
        fs::write(&p, Base64::encode_string(&[7u8; 32])).unwrap();
        fs::set_permissions(&p, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(
            load_key(&p)
                .unwrap_err()
                .to_string()
                .contains("readable by other")
        );
        fs::set_permissions(&p, fs::Permissions::from_mode(0o600)).unwrap();
        assert_eq!(load_key(&p).unwrap().to_bytes(), [7u8; 32]);
        fs::write(&p, Base64::encode_string(&[7u8; 16])).unwrap();
        assert!(load_key(&p).unwrap_err().to_string().contains("32-byte"));
        fs::write(&p, "!!notbase64!!").unwrap();
        assert!(load_key(&p).unwrap_err().to_string().contains("base64"));
    }
}
