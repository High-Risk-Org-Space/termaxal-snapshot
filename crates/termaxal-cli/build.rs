//! Embeds per-build metadata so `termaxal --version` identifies the exact build,
//! e.g. `0.1.10+215.dd188a8`. The semver part stays CARGO_PKG_VERSION (used for
//! update comparisons); the build number and commit come from git, or from the
//! TERMAXAL_BUILD_NUMBER / TERMAXAL_COMMIT env vars set by scripts/version_info.sh.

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

    // Rebuild when HEAD moves (works for normal checkouts and linked worktrees).
    if let Some(head) = git(&["rev-parse", "--git-path", "HEAD"]) {
        println!("cargo:rerun-if-changed={head}");
    }
    if let Some(r) = git(&["symbolic-ref", "-q", "HEAD"])
        && let Some(p) = git(&["rev-parse", "--git-path", &r])
    {
        println!("cargo:rerun-if-changed={p}");
    }
    if let Some(p) = git(&["rev-parse", "--git-path", "packed-refs"]) {
        println!("cargo:rerun-if-changed={p}");
    }

    let build = std::env::var("TERMAXAL_BUILD_NUMBER")
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| git(&["rev-list", "--count", "HEAD"]))
        .unwrap_or_else(|| "0".into());
    let commit = std::env::var("TERMAXAL_COMMIT")
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| git(&["rev-parse", "--short", "HEAD"]))
        .unwrap_or_else(|| "unknown".into());

    let version = std::env::var("CARGO_PKG_VERSION").unwrap();
    println!("cargo:rustc-env=TERMAXAL_LONG_VERSION={version}+{build}.{commit}");
    // Numeric build (commit count) for the self-updater's same-version comparison.
    let build_num: u64 = build.parse().unwrap_or(0);
    println!("cargo:rustc-env=TERMAXAL_BUILD_NUM={build_num}");
}
