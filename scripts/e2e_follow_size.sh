#!/usr/bin/env bash
# End-to-end tests: a local terminal attached with the CLI owns the shell's size,
# and the GUI follows that grid instead of resizing it - for a plain shell, and
# for tmux (the GUI's window is compared with `tmux capture-pane`). Also: a shell
# running `tmux attach` to a session that a terminal outside Termaxal is attached
# to; the GUI sizes the shell like that terminal. And one the daemon can't trace
# to tmux (as on an SSH host): the GUI sizes itself like the window tmux draws.
# Uses an isolated daemon (own HOME + socket); needs a debug CLI build and flutter.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="${TERMAXAL_BIN:-$REPO_ROOT/target/debug/termaxal}"
COLS="${COLS:-100}"
ROWS="${ROWS:-40}"
WORK="$(mktemp -d)"
trap 'tmux -L e2e kill-server 2>/dev/null; tmux -L e2epeer kill-server 2>/dev/null; tmux -L e2efill kill-server 2>/dev/null; kill $ATTACH_PID $TMUX_ATTACH_PID $PEER_PID $FILL_PID $DAEMON_PID 2>/dev/null || true; rm -rf "$WORK"' EXIT
TMUX_ATTACH_PID=
PEER_PID=
FILL_PID=

export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/home/.config" XDG_DATA_HOME="$WORK/home/.local/share"
export XDG_RUNTIME_DIR="$WORK" TERMAXAL_SOCKET="$WORK/d.sock" TERMAXAL_NO_AUTOSTART=true
export TMUX_TMPDIR="$WORK"
mkdir -p "$HOME"
REAL_HOME="$(getent passwd "$(id -u)" | cut -d: -f6)"

"$BIN" daemon run >"$WORK/daemon.log" 2>&1 &
DAEMON_PID=$!
ATTACH_PID=$DAEMON_PID
for _ in $(seq 50); do [ -S "$TERMAXAL_SOCKET" ] && break; sleep 0.1; done

# Shells are created at a different size (as if the GUI had opened them earlier).
open_shell() {
  python3 -I - "$TERMAXAL_SOCKET" "${1:-}" <<'PY'
import socket, json, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
params = {"host": "local", "cols": 80, "rows": 24, "term": "xterm-256color"}
if sys.argv[2]:
    params["command"] = sys.argv[2]
s.sendall(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "shell.open",
    "params": params}).encode() + b"\n")
print(json.loads(s.makefile().readline())["result"]["shell_id"])
PY
}
SHELL_ID="$(open_shell)"
TMUX_SHELL_ID="$(open_shell)"

# A "physical terminal" of COLS x ROWS attaches and prints a line wider than itself
# (it wraps there; the test then widens the terminal and expects it to un-wrap).
MARK_LEN=$((COLS + 40))
MARKER="$(printf 'M%.0s' $(seq "$MARK_LEN"))"
( sleep 1.5; printf 'clear; printf "%%s\\n" %s\n' "$MARKER"; sleep 120 ) \
  | script -qfc "stty cols $COLS rows $ROWS; '$BIN' shell attach $SHELL_ID" /dev/null >/dev/null 2>&1 &
ATTACH_PID=$!

# Second physical terminal: runs tmux and fills it with wide content, box-drawing
# characters and a line longer than the pane.
( sleep 1.5
  printf 'tmux -L e2e -f /dev/null new -s e2e\n'; sleep 1.5
  printf 'clear; for i in $(seq 1 60); do printf "row %%02d ─│┌┐└┘ %%s\\n" $i "%s"; done\n' "$MARKER"
  sleep 120 ) \
  | script -qfc "stty cols $COLS rows $ROWS; '$BIN' shell attach $TMUX_SHELL_ID" /dev/null >/dev/null 2>&1 &
TMUX_ATTACH_PID=$!

# A terminal outside Termaxal runs tmux directly (PEER_COLS x PEER_ROWS); a shell
# with no client attached then joins the same tmux session.
PEER_COLS="${PEER_COLS:-90}"
PEER_ROWS="${PEER_ROWS:-30}"
( sleep 120 ) | script -qfc "stty cols $PEER_COLS rows $PEER_ROWS; tmux -L e2epeer -f /dev/null new -s peer" /dev/null >/dev/null 2>&1 &
PEER_PID=$!
for _ in $(seq 50); do tmux -L e2epeer has-session -t peer 2>/dev/null && break; sleep 0.1; done
tmux -L e2epeer send-keys -t peer "clear; for i in \$(seq 1 50); do printf 'peer %02d ─│┌┐ %s\\n' \$i '$MARKER'; done" Enter
PEER_TTY="$(tmux -L e2epeer list-clients -F '#{client_tty}' | head -1)"
PEER_SHELL_ID="$(open_shell "tmux -L e2epeer attach -t peer")"

# Another terminal outside Termaxal (60x18) runs tmux; a shell joins the session
# through `script`, so the daemon sees no tmux client in its foreground.
( sleep 120 ) | script -qfc "stty cols 60 rows 18; tmux -L e2efill -f /dev/null new -s fill" /dev/null >/dev/null 2>&1 &
FILL_PID=$!
for _ in $(seq 50); do tmux -L e2efill has-session -t fill 2>/dev/null && break; sleep 0.1; done
tmux -L e2efill send-keys -t fill "clear; for i in \$(seq 1 40); do printf 'fill %02d ─│ %s\\n' \$i '$MARKER'; done" Enter
FILL_TTY="$(tmux -L e2efill list-clients -F '#{client_tty}' | head -1)"
FILL_SHELL_ID="$(open_shell "script -qfc 'tmux -L e2efill attach -t fill' /dev/null; exec sh")"
sleep 5

"$BIN" --json shell list

cd "$REPO_ROOT/apps/termaxal_gui"
env -u XDG_CONFIG_HOME -u XDG_DATA_HOME HOME="$REAL_HOME" \
TERMAXAL_E2E_SOCKET="$TERMAXAL_SOCKET" TERMAXAL_E2E_SHELL="$SHELL_ID" \
TERMAXAL_E2E_TMUX_SHELL="$TMUX_SHELL_ID" \
TERMAXAL_E2E_PEER_SHELL="$PEER_SHELL_ID" TERMAXAL_E2E_PEER_TTY="$PEER_TTY" \
TERMAXAL_E2E_FILL_SHELL="$FILL_SHELL_ID" TERMAXAL_E2E_FILL_TTY="$FILL_TTY" \
TERMAXAL_E2E_PEER_COLS="$PEER_COLS" TERMAXAL_E2E_PEER_ROWS="$PEER_ROWS" TERMAXAL_E2E_EXPORT_DIR="${E2E_EXPORT_DIR:-}" \
TERMAXAL_E2E_COLS="$COLS" TERMAXAL_E2E_ROWS="$ROWS" TERMAXAL_E2E_MARKER="$MARKER" \
  flutter test test/follow_size_e2e_test.dart test/follow_tmux_e2e_test.dart test/follow_tmux_peer_e2e_test.dart test/tmux_fill_e2e_test.dart
