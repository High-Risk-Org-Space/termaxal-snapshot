#!/usr/bin/env bash
# Per-commit Linux AppImage + Android APK autobuild (local only: no Actions minutes).
#
# Builds the tip of a branch in the isolated termaxal-build worktree via bg_builder.sh,
# signs both AppImage and APK (sign_dist.sh) and publishes them into the main repo's
# dist/, which the termaxal-dist container serves live on the tailnet.
#
# Started in the background by the post-commit / post-merge hooks (scripts/install_hooks.sh).
# Runs are serialized with a lock; commits that land while a build is running are
# coalesced into one build of the newest tip.
#
#   scripts/autobuild.sh [branch]            default: current branch
#   TERMAXAL_AUTOBUILD=0 git commit          skip the hook for one commit
#   TERMAXAL_AUTOBUILD_ANDROID=0 git commit  skip APK build for one commit
#   Log: .git/termaxal-autobuild/autobuild.log
set -euo pipefail

# Hooks run with GIT_DIR/GIT_INDEX_FILE etc. set for the committing worktree;
# they would misdirect the git commands bg_builder.sh runs in termaxal-build.
while IFS= read -r v; do unset "$v"; done < <(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p')

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GIT_COMMON="$(cd "$REPO_ROOT" && cd "$(git rev-parse --git-common-dir)" && pwd)"
STATE_DIR="$GIT_COMMON/termaxal-autobuild"
mkdir -p "$STATE_DIR"
BRANCH="${1:-$(git -C "$REPO_ROOT" symbolic-ref --short HEAD)}"

# Blocking lock: a waiter re-checks the tip after the running build finishes, so a
# commit can't slip in between "no newer commit" and the lock being released.
exec 9>"$STATE_DIR/lock"
flock 9

while :; do
  TIP="$(git -C "$REPO_ROOT" rev-parse "refs/heads/$BRANCH")"
  LAST="$(cat "$STATE_DIR/last_built" 2>/dev/null || true)"
  if [ "$TIP" = "$LAST" ]; then
    exit 0
  fi
  echo "[$(date -Is)] autobuild $BRANCH @ ${TIP:0:7}"
  if nice -n 10 "$REPO_ROOT/scripts/bg_builder.sh" "$TIP" 0; then
    echo "$TIP" > "$STATE_DIR/last_built"
    echo "[$(date -Is)] published ${TIP:0:7} to dist/"
  else
    # Don't retry a broken commit in a loop; the next commit triggers a new attempt.
    echo "$TIP" > "$STATE_DIR/last_built"
    echo "[$(date -Is)] BUILD FAILED for ${TIP:0:7}; dist/ left unchanged" >&2
    exit 1
  fi
done
