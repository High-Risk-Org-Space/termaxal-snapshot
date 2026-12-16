#!/usr/bin/env bash
# Installs the post-commit and post-merge hooks that start scripts/autobuild.sh
# in the background for commits/merges on the autobuild branches
# (git config termaxal.autobuildBranches, default "dev main").
# Idempotent; keeps any existing hook content (e.g. git-lfs).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOKS_DIR="$(cd "$REPO_ROOT" && git rev-parse --git-path hooks)"
case "$HOOKS_DIR" in /*) ;; *) HOOKS_DIR="$REPO_ROOT/$HOOKS_DIR" ;; esac
BEGIN="# >>> termaxal autobuild >>>"
END="# <<< termaxal autobuild <<<"

mkdir -p "$HOOKS_DIR"
for HOOK_NAME in post-commit post-merge; do
  HOOK="$HOOKS_DIR/$HOOK_NAME"
  [ -f "$HOOK" ] || printf '#!/bin/sh\n' > "$HOOK"
  # Drop a previous copy of our block, then append the current one.
  sed -i "/^$BEGIN\$/,/^$END\$/d" "$HOOK"
  cat >> "$HOOK" <<'HOOK_EOF'
# >>> termaxal autobuild >>>
# Background AppImage + Android APK build + publish to dist/ for each commit (scripts/autobuild.sh).
if [ "${TERMAXAL_AUTOBUILD:-1}" != "0" ]; then
  _tb_branch="$(git symbolic-ref -q --short HEAD || true)"
  _tb_root="$(git rev-parse --show-toplevel)"
  _tb_state="$(git rev-parse --git-common-dir)/termaxal-autobuild"
  for _tb_b in $(git config --get termaxal.autobuildBranches || echo "dev main"); do
    if [ -n "$_tb_branch" ] && [ "$_tb_branch" = "$_tb_b" ] && [ -x "$_tb_root/scripts/autobuild.sh" ]; then
      mkdir -p "$_tb_state"
      setsid nohup "$_tb_root/scripts/autobuild.sh" "$_tb_branch" >>"$_tb_state/autobuild.log" 2>&1 </dev/null &
      echo "termaxal: AppImage + APK autobuild queued for $_tb_branch (log: $_tb_state/autobuild.log)"
      break
    fi
  done
fi
# <<< termaxal autobuild <<<
HOOK_EOF
  chmod +x "$HOOK"
  echo "Installed autobuild block in $HOOK"
done
