// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license
// that can be found in the LICENSE file at the root of the repository.

//! Termaxal core engine.
//!
//! Everything a frontend needs lives here so it can be hosted two ways:
//! * **Daemon mode** (desktop): [`daemon::run`] in the `termaxal` binary
//!   (`termaxal daemon run` / `start`) serves the [`Engine`] over a local
//!   socket (Unix) or named pipe (Windows); CLI, TUI and GUI attach as clients
//!   and can come and go without dropping sessions.
//! * **Embedded mode** (Android today): the host starts an in-process daemon
//!   via [`daemon::termaxal_embedded_daemon_start`] (`dart:ffi` / `cdylib`)
//!   and then uses the same JSON-RPC protocol on a local socket.
//!   The C ABI is also intended for iOS, but the Flutter app does not start it
//!   there yet. `flutter_rust_bridge` is not used.

pub mod daemon;
pub mod diag;
pub mod error;
pub mod handoff;
pub mod importer;
pub mod ipc;
pub mod keymgr;
pub mod paths;
pub mod probe;
pub mod proc;
pub mod protocol;
pub mod redact;
pub mod sftp;
pub mod shell;
pub mod ssh;
pub mod target;
#[cfg(unix)]
pub mod tmux_peer;
pub mod tunnel;
pub mod vault;
#[cfg(windows)]
pub mod win;

pub use error::{Error, Result};
pub use handoff::{HANDOFF_SCHEME, HandoffPayload, HandoffTunnel};
pub use importer::{
    DesktopScanReport, ImportFormat, ImportResult, ImportedKeyInfo, append_to_ssh_config,
    detect_format, parse_import, scan_desktop,
};
pub use keymgr::{
    KeyExportParams, KeyExportResult, KeyGenParams, KeyGenResult, KeyInstallParams,
    KeyInstallResult, SshKeyInfo,
};
pub use probe::{DiscoveredTarget, NetworkInterfaceInfo, ProbeScanParams, ProbeScanResult};
pub use target::EngineConfig;
pub use tunnel::Engine;
pub use vault::{
    VaultData, VaultHost, VaultManager, VaultPreset, VaultPresetForward, VaultStatus,
    VaultSyncConfig, VaultSyncStatus,
};

pub const VERSION: &str = env!("CARGO_PKG_VERSION");
/// Exact build, e.g. `0.1.11+85.ed30c60` (see build.rs).
pub const BUILD: &str = env!("TERMAXAL_CORE_BUILD");

pub(crate) fn now_unix() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}
