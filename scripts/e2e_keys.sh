#!/usr/bin/env bash
# End-to-end test of keyboard input: the GUI's terminal screen is driven with key
# events against a real daemon, and a raw-mode program in the shell prints every
# read as [hex], so each key's exact bytes are checked (Enter, Ctrl+…, Alt+…,
# arrows in normal and application cursor mode, soft-keyboard newline).
# Uses an isolated daemon (own HOME + socket); needs a debug CLI build and flutter.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="${TERMAXAL_BIN:-$REPO_ROOT/target/debug/termaxal}"
WORK="$(mktemp -d)"
trap 'kill $DAEMON_PID 2>/dev/null || true; rm -rf "$WORK"' EXIT

export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/home/.config" XDG_DATA_HOME="$WORK/home/.local/share"
export XDG_RUNTIME_DIR="$WORK" TERMAXAL_SOCKET="$WORK/d.sock" TERMAXAL_NO_AUTOSTART=true
mkdir -p "$HOME"
REAL_HOME="$(getent passwd "$(id -u)" | cut -d: -f6)"

"$BIN" daemon run >"$WORK/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 50); do [ -S "$TERMAXAL_SOCKET" ] && break; sleep 0.1; done

# Raw tty, one [hex] line per read; Ctrl+A switches to application cursor keys.
cat >"$WORK/keys.py" <<'PY'
import os, tty
tty.setraw(0)
os.write(1, b"READY\r\n")
while True:
    b = os.read(0, 1024)
    if not b:
        break
    os.write(1, b"[" + b.hex().encode() + b"]\r\n")
    if b == b"\x01":
        os.write(1, b"\x1b[?1h")
PY

SHELL_ID="$(python3 -I - "$TERMAXAL_SOCKET" "python3 -I $WORK/keys.py" <<'PY'
import socket, json, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
s.sendall(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "shell.open", "params": {
    "host": "local", "cols": 100, "rows": 40, "term": "xterm-256color", "command": sys.argv[2]}}).encode() + b"\n")
print(json.loads(s.makefile().readline())["result"]["shell_id"])
PY
)"

cd "$REPO_ROOT/apps/termaxal_gui"
HOME="$REAL_HOME" TERMAXAL_E2E_SOCKET="$TERMAXAL_SOCKET" TERMAXAL_E2E_KEYS_SHELL="$SHELL_ID" \
  flutter test test/key_input_e2e_test.dart
