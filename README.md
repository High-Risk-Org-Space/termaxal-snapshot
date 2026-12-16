# Termaxal (Terminal + Maximalist)

A cross-platform SSH workspace, universal port router, and SFTP file manager with **hot-switchable CLI, TUI, and GUI frontends** for Linux, WSL2, macOS, Windows, and Android.

Current version: **0.1.18** (see [CHANGELOG.md](CHANGELOG.md)).

---

## The Vision

Most remote access and SSH tools force users to compromise:
- **Desktop & WSL2 users** juggle separate terminal emulators, manual port-forwarding flags, and detached SFTP GUI clients.
- **External applications** (database GUIs, local dev servers, background scripts) lack a standard, programmable way to request on-demand SSH tunnels and manage forwarded ports cleanly.
- **Resource-sensitive environments** suffer from bloated graphical clients when all that is needed is a headless tunnel or terminal dashboard.
- **Privacy & Security** are often surrendered to closed-source, proprietary sync clouds charging recurring subscription fees.

**Termaxal** bridges this divide with a modular terminal and connection workstation:
- **Hot-Switchable Modes (CLI, TUI, GUI)**: Run headless via the same `termaxal` binary in daemon mode (`termaxal daemon start` / `termaxal daemon run`), an interactive terminal dashboard (`ratatui` TUI), or a Flutter GUI workstation—switching between them without dropping active sessions.
- **Universal Connection & Port Router**: External programs, scripts, and dev tools can request tunnels, query port state, and route traffic over a local JSON-RPC socket (or Windows named pipe) and CLI commands.
- **Inline CWD-Synced SFTP Drawer**: Remote file browsing tracks the shell's active `$PWD` via OSC 7.
- **Terminal Toolkit**: Mouse selection that keeps scrolling past the edges (and with the wheel), double/triple-click for words/lines, Alt+drag for a block, Shift+click to extend; Ctrl/Cmd+click opens links (plain URLs and OSC 8 hyperlinks); find in scrollback (Ctrl+Shift+F); copy on select and middle-click paste; confirmation before multi-line pastes; programs can copy to your clipboard over OSC 52 (tmux, vim, remote hosts), and reading it is asked first.
- **SFTP File Manager**: Upload/download files and folders (also by dropping files from the desktop), rename, move (drag onto a folder or cut/paste), copy, delete with confirmation, permissions and properties, a background transfer queue, and folder sync (upload, download or both ways, optionally kept in sync). The same operations are in the CLI (`termaxal sftp ls|cat|get|put|cp|mv|rm -r|mkdir -p|chmod|stat`).
- **Visual & TUI Port Forwarding Switchboard**: Interactive matrix for Local (`-L`), Remote (`-R`), and Dynamic SOCKS5 (`-D`) tunnels with live health and throughput telemetry.
- **Decentralized E2EE Sync**: The configuration vault is encrypted locally with Argon2id and ChaCha20-Poly1305. Sync backends in this tree are Git and a local/remote file path (for example a Syncthing or Nextcloud-synced folder). WebDAV as a protocol backend is not implemented.
- **Strictly Private & Confidential**: Proprietary (All Rights Reserved) with zero remote telemetry. Third-party dependencies are permissively licensed (MIT / Apache-2.0 / BSD-3-Clause).

---

## Documentation

* [Setup](docs/SETUP.md) — prerequisites, build, and run
* [Testing](docs/TESTING.md) — Rust and Flutter tests, including e2e scripts
* [Architecture](docs/ARCHITECTURE.md) — how the daemon, frontends, and vault fit together
* [CLI reference](docs/CLI.md)
* [IPC and library API](docs/API.md) — JSON-RPC methods, socket paths, `termaxal-core`
* [Project Specification](docs/SPECIFICATION.md) — longer product/architecture specification
* [Distribution server notes](docs/DIST_SERVER.md)
* [Vendored Dependencies & Provenance](vendor/README.md)
* [CHANGELOG](CHANGELOG.md)

---

## Quick Start (Rust Daemon, CLI & TUI)

Requires Rust **1.89+** (the workspace `rust-version`; this tree uses edition 2024). There is no `rust-toolchain.toml` on `dev`.

```bash
# Build the standalone `termaxal` binary (CLI, TUI, and daemon)
cargo build --release -p termaxal-cli

# Launch the interactive TUI dashboard (also the default if you run the binary
# with no subcommand). The CLI auto-starts the background daemon unless
# TERMAXAL_NO_AUTOSTART is set or you pass --no-autostart.
./target/release/termaxal

# Forward a local port (-L) using ~/.ssh/config aliases, with automatic
# ephemeral port fallback unless you pass --strict-port
./target/release/termaxal tunnel up gpu-cluster 8188

# Start a dynamic SOCKS5 proxy (-D) on 127.0.0.1:1080 (1080 is the default)
./target/release/termaxal tunnel socks gpu-cluster -p 1080

# Expose a local port on the remote SSH host (-R): remote 9000 -> local 3000
./target/release/termaxal tunnel remote gpu-cluster 9000 3000

# Run a command with an on-demand connection-scoped tunnel
# ($TERMAXAL_FORWARDED_PORT is the first assigned local port)
./target/release/termaxal exec -t prod-db:5432 -- psql -h 127.0.0.1 -p "$TERMAXAL_FORWARDED_PORT"

# Inspect active tunnels and multiplexed SSH sessions (human or --json)
./target/release/termaxal tunnel list
./target/release/termaxal status --json

# Probe network interfaces, VPNs/bridges (Tailscale, NetBird, WireGuard, Docker)
# and the LAN for SSH
./target/release/termaxal probe --interfaces
./target/release/termaxal probe --port 22 --timeout 400

# SSH key management (Ed25519, RSA, or ECDSA). New keys are written under ~/.ssh/
./target/release/termaxal key list
./target/release/termaxal key gen --name id_termaxal_ed25519 --algo ed25519 -C "admin@workstation"
./target/release/termaxal key export id_termaxal_ed25519 --authorized-keys
./target/release/termaxal key export id_termaxal_ed25519 --copy-id
```

Global flags include `--json`, `--socket` / `TERMAXAL_SOCKET`, and `--no-autostart` / `TERMAXAL_NO_AUTOSTART`. Full command help is in [docs/CLI.md](docs/CLI.md) or `termaxal --help`.

---

## Supported Target Architectures

Builds and first-party packaging scripts in this tree cover:

- **Linux**: `x64` (`x86_64` / `amd64`) — `scripts/build_linux.sh` produces the AppImage and standalone CLI
- **Windows**: `x64` (`x86_64`) — built by the manual `.github/workflows/release.yml` workflow
- **Android**: `arm64-v8a` — `scripts/build_android.sh` cross-compiles `libtermaxal_core.so` and the Flutter APK

The Rust core and Flutter desktop app also include **macOS** (Apple Silicon / ARM64) support, but there is no in-repo macOS packaging script; [docs/DIST_SERVER.md](docs/DIST_SERVER.md) still lists the macOS artifact as later.

**iOS is out of scope** (owner decision, 5 Dec 2026). The `apps/termaxal_gui/ios` directory is leftover Flutter scaffolding; the GUI only starts the embedded core on **Android**, and no iOS build, packaging, or support is planned.

---

## Technology Stack

- **Unified Core & Daemon**: Rust — crate `termaxal-core` plus a single binary (`termaxal` from `termaxal-cli`) that combines the connection engine ([`russh`](https://github.com/warp-tech/russh), vendored, `ring` backend), a JSON-RPC IPC server, port router, CLI, and interactive TUI. Daemon mode is `termaxal daemon …`, not a separate crate.
- **CLI & TUI Frontend**: Rust ([`ratatui`](https://github.com/ratatui/ratatui), vendored) — no display server required; suited to Linux/WSL2.
- **GUI Frontend**: Flutter (Dart) in `apps/termaxal_gui` — desktop (Linux, Windows, macOS) talks to the daemon over the local JSON-RPC socket or named pipe; Android loads `libtermaxal_core.so` in-process via `dart:ffi` and then uses the same JSON-RPC protocol on a local socket.
- **Terminal Core**: [`xterm`](https://pub.dev/packages/xterm) / xterm.dart in the GUI, and a native PTY/stream TUI.
- **Vault Security**: Argon2id key derivation and ChaCha20-Poly1305 authenticated encryption of `vault.enc`. On Android, the optional device-lock flow wraps the backup passphrase in Android Keystore (AES-256-GCM). There is no `age` crate and no `flutter_secure_storage` dependency.

---

## License & Proprietary Notice

Copyright (c) 2026 Termaxal Authors. All rights reserved.

Termaxal source code and binary distributions are proprietary and confidential. Unauthorized copying, distribution, decompilation, or transmission is strictly prohibited. For details, see [LICENSE](LICENSE) and [NOTICE](NOTICE).

Third-party open-source components used by Termaxal are listed in [THIRD_PARTY_LICENSES.txt](THIRD_PARTY_LICENSES.txt) with their respective permissive licenses (MIT, Apache-2.0, BSD-3-Clause).
