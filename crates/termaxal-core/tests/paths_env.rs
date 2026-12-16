//! Environment-variable precedence for `paths`. Lives in its own integration
//! test binary (own process) and uses one test fn so env mutation can't race.
#![cfg(unix)]

use std::path::PathBuf;
use termaxal_core::paths;

fn set(k: &str, v: &str) {
    // SAFETY: single test in this process; no other threads read env here.
    unsafe { std::env::set_var(k, v) }
}
fn unset(k: &str) {
    // SAFETY: as above.
    unsafe { std::env::remove_var(k) }
}

#[test]
fn env_precedence_for_paths() {
    for k in [
        "TERMAXAL_RUNTIME_DIR",
        "XDG_RUNTIME_DIR",
        "TERMAXAL_SOCKET",
        "TERMAXAL_CONFIG_DIR",
        "XDG_CONFIG_HOME",
        "TERMAXAL_VAULT",
    ] {
        unset(k);
    }

    // runtime_dir: fallback, XDG, then explicit override.
    assert_eq!(
        paths::runtime_dir(),
        std::env::temp_dir().join(format!("termaxal-{}", paths::uid()))
    );
    set("XDG_RUNTIME_DIR", "/xdg/run");
    assert_eq!(paths::runtime_dir(), PathBuf::from("/xdg/run/termaxal"));
    set("XDG_RUNTIME_DIR", "");
    assert_ne!(paths::runtime_dir(), PathBuf::from("/termaxal"));
    set("XDG_RUNTIME_DIR", "/xdg/run");
    set("TERMAXAL_RUNTIME_DIR", "/explicit/rt");
    assert_eq!(paths::runtime_dir(), PathBuf::from("/explicit/rt"));

    // socket_path
    assert_eq!(
        paths::socket_path(),
        PathBuf::from("/explicit/rt/termaxald.sock")
    );
    set("TERMAXAL_SOCKET", "/custom.sock");
    assert_eq!(paths::socket_path(), PathBuf::from("/custom.sock"));
    set("TERMAXAL_SOCKET", "");
    assert_eq!(
        paths::socket_path(),
        PathBuf::from("/explicit/rt/termaxald.sock")
    );

    // config_dir and vault_path
    set("XDG_CONFIG_HOME", "/xdg/cfg");
    assert_eq!(paths::config_dir(), PathBuf::from("/xdg/cfg/termaxal"));
    assert_eq!(
        paths::vault_path(),
        PathBuf::from("/xdg/cfg/termaxal/vault.enc")
    );
    set("TERMAXAL_CONFIG_DIR", "/explicit/cfg");
    assert_eq!(paths::config_dir(), PathBuf::from("/explicit/cfg"));
    assert_eq!(
        paths::vault_path(),
        PathBuf::from("/explicit/cfg/vault.enc")
    );
    set("TERMAXAL_VAULT", "/my/vault");
    assert_eq!(paths::vault_path(), PathBuf::from("/my/vault"));

    // log_path honours XDG_STATE_HOME and always ends in termaxal/termaxald.log
    set("XDG_STATE_HOME", "/xdg/state");
    assert_eq!(
        paths::log_path(),
        PathBuf::from("/xdg/state/termaxal/termaxald.log")
    );
    unset("XDG_STATE_HOME");
    assert!(paths::log_path().ends_with("termaxal/termaxald.log"));
}
