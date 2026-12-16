//! Embeds the exact build (e.g. `0.1.11+85.ed30c60`) so `daemon.status` can report
//! it and clients can tell a daemon left running from an older build. Same source
//! as termaxal-cli's build.rs: TERMAXAL_BUILD_NUMBER / TERMAXAL_COMMIT (set by
//! scripts/version_info.sh), else git.

use std::process::Command;

fn git(args: &[&str]) -> Option<String> {
    let out = Command::new("git").args(args).output().ok()?;
    if !out.status.success() {
        return None;
    }
    let s = String::from_utf8(out.stdout).ok()?.trim().to_string();
    (!s.is_empty()).then_some(s)
}

fn main() {
    println!("cargo:rerun-if-env-changed=TERMAXAL_BUILD_NUMBER");
    println!("cargo:rerun-if-env-changed=TERMAXAL_COMMIT");
    if let Some(head) = git(&["rev-parse", "--git-path", "HEAD"]) {
        println!("cargo:rerun-if-changed={head}");
    }
    if let Some(r) = git(&["symbolic-ref", "-q", "HEAD"])
        && let Some(p) = git(&["rev-parse", "--git-path", &r])
    {
        println!("cargo:rerun-if-changed={p}");
    }

    let env = |k: &str| std::env::var(k).ok().filter(|s| !s.is_empty());
    let build = env("TERMAXAL_BUILD_NUMBER")
        .or_else(|| git(&["rev-list", "--count", "HEAD"]))
        .unwrap_or_else(|| "0".into());
    let commit = env("TERMAXAL_COMMIT")
        .or_else(|| git(&["rev-parse", "--short", "HEAD"]))
        .unwrap_or_else(|| "unknown".into());
    let version = std::env::var("CARGO_PKG_VERSION").unwrap();
    println!("cargo:rustc-env=TERMAXAL_CORE_BUILD={version}+{build}.{commit}");
}
