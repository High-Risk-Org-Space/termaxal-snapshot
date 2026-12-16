# termaxal_gui

Flutter GUI for Termaxal: SSH terminal, port-forward switchboard, SFTP file manager, and vault UI.

This is not a standalone app. The desktop build talks to the `termaxal` daemon over a local JSON-RPC socket (Unix) or named pipe (Windows). The Android build bundles `libtermaxal_core.so` and starts an in-process daemon via `dart:ffi`, then uses the same JSON-RPC protocol. `flutter_rust_bridge` is not used.

Root documentation: [README.md](../../README.md), [docs/SETUP.md](../../docs/SETUP.md), [docs/TESTING.md](../../docs/TESTING.md), [docs/ARCHITECTURE.md](../../docs/ARCHITECTURE.md), [docs/API.md](../../docs/API.md).

## Prerequisites

- Flutter (the release workflow pins **3.47.9**; other 3.x versions may work).
- A built `termaxal` CLI for desktop runs (`cargo build -p termaxal-cli` from the repo root), on `PATH` or next to the GUI executable.
- For Android: run `scripts/build_android.sh` from the repo root so `libtermaxal_core.so` is placed in `android/app/src/main/jniLibs/arm64-v8a`.

Package version in `pubspec.yaml` is `0.1.18+18`, matching the workspace crate version.

## Run

```bash
cd apps/termaxal_gui
flutter pub get
flutter run                # connected device or desktop target
flutter run -d linux
```

The client looks for the daemon socket at `$TERMAXAL_SOCKET`, then (on Unix) `$XDG_RUNTIME_DIR/termaxal/termaxald.sock` if that file exists, then under `/tmp/termaxal-*`. On Android it uses `<systemTemp>/termaxal/termaxald.sock`.

iOS: out of scope. The `ios/` Xcode project is leftover Flutter scaffolding; this app does not start the embedded Rust core on iOS and no iOS packaging is planned.

## Test

```bash
cd apps/termaxal_gui
flutter test
```

`*_e2e_test.dart` files skip unless `TERMAXAL_E2E_*` variables are set. To run those, use the repo-root scripts `scripts/e2e_keys.sh`, `scripts/e2e_follow_size.sh`, and `scripts/e2e_sftp.sh` (they start an isolated daemon). See [docs/TESTING.md](../../docs/TESTING.md).
