#!/usr/bin/env bash
# Local Windows x64 cross-check of the Rust crates: no Windows host, no
# GitHub Actions minutes. Uses zig (via the `ziglang` + `cargo-zigbuild` PyPI
# wheels, installed into the gitignored build/wintool venv) as the MinGW C
# compiler/linker for the x86_64-pc-windows-gnu target.
#
#   scripts/check_windows.sh            cargo check + clippy (Windows target)
#   scripts/check_windows.sh --build    also link target/x86_64-pc-windows-gnu/release/termaxal.exe
#
# The Flutter GUI cannot be cross-built from Linux; that needs a Windows host
# (or the manual workflow_dispatch job in .github/workflows/release.yml).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"
TOOL="$REPO_ROOT/build/wintool"
TARGET=x86_64-pc-windows-gnu

rustup target list --installed | grep -qx "$TARGET" || rustup target add "$TARGET"

if [ ! -x "$TOOL/bin/cargo-zigbuild" ]; then
  echo "=== Installing zig toolchain into build/wintool (one-time) ==="
  python3 -m venv "$TOOL"
  "$TOOL/bin/pip" install -q ziglang cargo-zigbuild
fi

# cc-rs (ring's build script) looks for x86_64-w64-mingw32-gcc during `cargo check`.
mkdir -p "$TOOL/shim"
cat > "$TOOL/shim/x86_64-w64-mingw32-gcc" <<EOF
#!/bin/bash
args=()
for a in "\$@"; do case "\$a" in --target=*) ;; *) args+=("\$a");; esac; done
exec "$TOOL/bin/python" -m ziglang cc -target x86_64-windows-gnu "\${args[@]}"
EOF
cat > "$TOOL/shim/x86_64-w64-mingw32-ar" <<EOF
#!/bin/sh
exec "$TOOL/bin/python" -m ziglang ar "\$@"
EOF
chmod +x "$TOOL/shim/"*
export PATH="$TOOL/bin:$TOOL/shim:$PATH"
# winapi's bundled import libs don't resolve under zig's linker; use zig's MinGW ones.
export WINAPI_NO_BUNDLED_LIBRARIES=1

echo "=== cargo check ($TARGET) ==="
cargo check --workspace --all-targets --target "$TARGET"
if cargo clippy --version >/dev/null 2>&1; then
  echo "=== cargo clippy ($TARGET) ==="
  cargo clippy --workspace --all-targets --target "$TARGET" --quiet
fi

if [ "${1:-}" = "--build" ]; then
  echo "=== Linking termaxal.exe ==="
  unset TERMAXAL_BUILD_NUMBER TERMAXAL_COMMIT
  source "$REPO_ROOT/scripts/version_info.sh"
  cargo zigbuild --release -p termaxal-cli --target "$TARGET"
  ls -lh "target/$TARGET/release/termaxal.exe"
fi
echo "=== Windows check OK ==="
