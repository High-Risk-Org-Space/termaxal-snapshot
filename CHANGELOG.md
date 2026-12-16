# Changelog

Versions follow the `chore(release): bump version to …` commits in git (author dates converted to Australia/Sydney, AEDT, UTC+11). Notes are summarized from commit subjects in each range — not a substitute for `git log`. Tags `v0.1.4` and `v0.1.6` exist in the repository; there is no matching bump-commit message in the sequence below.

The crate version on `dev` is **0.1.18**.

## Unreleased

- SSH: unknown host keys always require interactive confirmation (CLI prompt, GUI dialog, TUI); `--accept-new` is deprecated and ignored (warns on stderr); non-interactive callers are refused with guidance. Changed keys still hard-fail.

## 0.1.18 — 2026-11-25

- Smart SSH key install: read-only precheck, surgical sudo, rollback, StrictModes, `chattr` / macOS-BSD portability.
- Manual editing of vault hosts, presets, and `~/.ssh/config`; imports stored in the vault.
- Multi-interface host export, `ssh://` import, device-lock / vault-protected key badge.
- Android hardening against overlays, untrusted IMEs, clipboard sniffing, and background exposure.
- Exec failure handling and additional mock SSH exec tests.

## 0.1.17 — 2026-11-23

- Resolve `VaultHost` hostname, port, and identity by alias on connect.
- Host/client key export commands and an importable `ssh://` server string.
- Mobile layout fix for squeezed text on Vault, Shells, and Switchboard cards.

## 0.1.16 — 2026-11-22

- Android one-tap updates via `PackageInstaller.Session`.

## 0.1.15 — 2026-11-22

- Device-lock vault unlock, resumable update checkpoints, and multi-format key export.

## 0.1.14 — 2026-11-22

- Android in-process embedded Rust daemon (`libtermaxal_core.so` via `dart:ffi`).
- Local feature self-test suite with automatic failure reports.

## 0.1.13 — 2026-11-22

- Android private release keystore signing; app label set to Termaxal.
- Mobile SafeArea, tap-to-copy errors, responsive tools tab, Android update URL resolution.

## 0.1.12 — 2026-11-22

- One-time-password SSH key setup (`ssh-copy-id` style) and VPN-disconnected detection.
- Encrypted key passphrase prompt; Windows ssh-agent and log redaction fixes.
- Auto-build and release Linux AppImage and Android APK on commits (local autobuild).

## 0.1.11 — 2026-11-15

- Signed self-update for every platform, including restart-to-update.
- Native Windows daemon, SSH agent, and local shells (no WSL required).
- Build stamped with commit count and SHA; per-commit AppImage autobuild into `dist/`.
- Dist-server maintainer notes (`docs/DIST_SERVER.md`).

## 0.1.10 — 2026-11-12

- Parallel Tailscale and LAN update-endpoint discovery, with fallback signature verification.
- Update readiness probe and binary authenticity signing.

## 0.1.9 — 2026-11-12

- Linux x64 AppImage is the default published desktop artifact.

## 0.1.8 — 2026-11-12

- Terminal replay sanitization, saved ssh_config / Tailscale / vault username resolution, connection diagnostics.

## 0.1.7 — 2026-11-12

- Pre-release detection in the GitHub update fallback; optional vault setup UX.
- tmux status / terminal redraw fixes.

## 0.1.5 — 2026-11-12

- Version numbering aligned to the 0.1.x sequence.

## 0.1.3 — 2026-11-11

- Version bump (see `git log` for the short intervening window).

## 0.1.2 — 2026-11-11

- Version bump.

## 0.1.1 — 2026-11-11

- Version bump for update verification.

## 0.1.0 pre-releases — 2026-11-09

Tagged `v0.1.0-pre1` through `v0.1.0-pre5`: early unified-binary, licensing, and first multi-platform packaging work. See the annotated tags for the original subjects.
