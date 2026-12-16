#!/usr/bin/env bash
# End-to-end tests of the GUI's file manager against a real SSH/SFTP server:
# termaxal-testsshd serves a temp folder, an isolated daemon (own HOME, socket,
# ssh_config and known_hosts) connects to it as host "e2e-sftp", and the Dart
# tests drive HostFiles, transfers, sync and the FileBrowser widget through the
# daemon, checking the results on disk.
# Needs cargo and flutter; builds debug binaries.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cargo build -q -p termaxal-cli -p termaxal-testsshd --manifest-path "$REPO_ROOT/Cargo.toml"
BIN="$REPO_ROOT/target/debug/termaxal"
SSHD="$REPO_ROOT/target/debug/termaxal-testsshd"

WORK="$(mktemp -d)"
trap 'kill $DAEMON_PID $SSHD_PID 2>/dev/null || true; rm -rf "$WORK"' EXIT
DAEMON_PID=
SSHD_PID=

REAL_HOME="$(getent passwd "$(id -u)" | cut -d: -f6)"
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/home/.config" XDG_DATA_HOME="$WORK/home/.local/share"
export XDG_RUNTIME_DIR="$WORK" TERMAXAL_SOCKET="$WORK/d.sock" TERMAXAL_NO_AUTOSTART=true
mkdir -p "$HOME/.ssh" "$WORK/root" "$WORK/local"
chmod 700 "$HOME/.ssh"
ssh-keygen -q -t ed25519 -N '' -C e2e -f "$HOME/.ssh/id_e2e"

"$SSHD" --root "$WORK/root" --authorized "$HOME/.ssh/id_e2e.pub" \
  --known-hosts "$HOME/.ssh/known_hosts" --max-read 32768 >"$WORK/sshd.out" 2>&1 &
SSHD_PID=$!
for _ in $(seq 100); do grep -q listening "$WORK/sshd.out" && break; sleep 0.05; done
PORT="$(sed -n 's/.*127.0.0.1:\([0-9]*\).*/\1/p' "$WORK/sshd.out")"
[ -n "$PORT" ] || { cat "$WORK/sshd.out"; exit 1; }
cat >"$HOME/.ssh/config" <<CFG
Host e2e-sftp
  HostName 127.0.0.1
  Port $PORT
  User tester
  IdentityFile $HOME/.ssh/id_e2e
  IdentitiesOnly yes
CFG

"$BIN" daemon run >"$WORK/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 50); do [ -S "$TERMAXAL_SOCKET" ] && break; sleep 0.1; done

# The CLI's file commands against the same server.
"$BIN" sftp mkdir -p e2e-sftp /cli/a/b
printf 'hello' >"$WORK/root/cli/a/b/f.txt"
"$BIN" sftp cp e2e-sftp /cli/a /cli/a2
"$BIN" sftp mv e2e-sftp /cli/a2/b/f.txt /cli/moved.txt
"$BIN" sftp chmod e2e-sftp 640 /cli/moved.txt
"$BIN" sftp stat e2e-sftp /cli/moved.txt
[ "$(stat -c %a "$WORK/root/cli/moved.txt")" = 640 ] && [ "$(cat "$WORK/root/cli/moved.txt")" = hello ]
"$BIN" sftp rm -r e2e-sftp /cli/a
[ ! -e "$WORK/root/cli/a" ] && [ -d "$WORK/root/cli/a2/b" ]
if "$BIN" sftp stat e2e-sftp /cli/a >/dev/null; then echo "stat of a missing path must fail"; exit 1; fi
rm -rf "$WORK/root/cli"
echo "CLI file commands OK"

cd "$REPO_ROOT/apps/termaxal_gui"
# flutter itself runs with the real HOME (its caches); the daemon above keeps the isolated one.
env -u XDG_CONFIG_HOME -u XDG_DATA_HOME HOME="$REAL_HOME" \
TERMAXAL_E2E_SOCKET="$TERMAXAL_SOCKET" TERMAXAL_E2E_SFTP_HOST=e2e-sftp \
TERMAXAL_E2E_SFTP_ROOT="$WORK/root" TERMAXAL_E2E_LOCAL="$WORK/local" \
  flutter test test/sftp_e2e_test.dart "$@" || { echo "--- daemon log"; tail -40 "$WORK/daemon.log"; exit 1; }
