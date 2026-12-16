#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# Mode: 'patch' (default, bumps last component: e.g. 0.1.2 -> 0.1.3),
#       'minor' (bumps middle component: e.g. 0.1.2 -> 0.2.0)
MODE="${1:-patch}"
DRY_RUN="${DRY_RUN:-0}"

# A bump must land on a branch. In a detached checkout (e.g. the termaxal-build
# worktree) the commit would be orphaned and the push would fail.
if [ "$DRY_RUN" != "1" ] && ! git symbolic-ref -q HEAD >/dev/null; then
  echo "Error: bump_version.sh needs a branch checkout (HEAD is detached)." >&2
  echo "       Bump in the main repo first, then build that commit." >&2
  exit 1
fi

# 1. Read current version from Cargo.toml
CURRENT_VER=$(grep -E '^[[:space:]]*version[[:space:]]*=[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+"' Cargo.toml | head -n 1 | sed -E 's/.*"([0-9]+\.[0-9]+\.[0-9]+)".*/\1/')
if [ -z "$CURRENT_VER" ]; then
  echo "Error: Could not extract current version from Cargo.toml" >&2
  exit 1
fi

IFS='.' read -r MAJOR MINOR PATCH <<< "$CURRENT_VER"

calculate_next() {
  local maj="$1"
  local min="$2"
  local pat="$3"
  local mode="$4"

  if [ "$mode" = "minor" ]; then
    local next_min=$((min + 1))
    echo "${maj}.${next_min}.0"
  else
    local next_pat=$((pat + 1))
    echo "${maj}.${min}.${next_pat}"
  fi
}

NEXT_VER=$(calculate_next "$MAJOR" "$MINOR" "$PATCH" "$MODE")

# Fetch remote tags quietly to make sure we don't collide with existing remote tags
git fetch --tags origin >/dev/null 2>&1 || true

# Helper to check if tag already exists in local git, remote git, or GitHub releases
tag_exists() {
  local check_tag="$1"
  if git rev-parse "refs/tags/${check_tag}" >/dev/null 2>&1; then
    return 0
  fi
  if git tag -l "${check_tag}" | grep -q "^${check_tag}$"; then
    return 0
  fi
  if command -v gh >/dev/null 2>&1; then
    if gh release view "${check_tag}" >/dev/null 2>&1; then
      return 0
    fi
  fi
  return 1
}

# Automatically advance until we find an unused version tag
while tag_exists "v${NEXT_VER}"; do
  IFS='.' read -r MAJOR MINOR PATCH <<< "$NEXT_VER"
  NEXT_VER=$(calculate_next "$MAJOR" "$MINOR" "$PATCH" "$MODE")
done

if [ "$DRY_RUN" = "1" ]; then
  echo "$NEXT_VER"
  exit 0
fi

echo "=== Auto-Bumping Version Ahead: $CURRENT_VER -> $NEXT_VER (Tag: v$NEXT_VER) ==="

# 2. Update Cargo.toml
sed -i.bak -E "s/version = \"${CURRENT_VER}\"/version = \"${NEXT_VER}\"/" Cargo.toml
rm -f Cargo.toml.bak

# 3. Update apps/termaxal_gui/pubspec.yaml
if [ -f apps/termaxal_gui/pubspec.yaml ]; then
  CURRENT_BUILD=$(grep -E '^[[:space:]]*version:[[:space:]]*' apps/termaxal_gui/pubspec.yaml | sed -E 's/.*\+([0-9]+).*/\1/')
  if [ -z "$CURRENT_BUILD" ] || [ "$CURRENT_BUILD" = "$CURRENT_VER" ]; then
    NEXT_BUILD=1
  else
    NEXT_BUILD=$((CURRENT_BUILD + 1))
  fi
  sed -i.bak -E "s/^[[:space:]]*version:[[:space:]]*.+/version: ${NEXT_VER}+${NEXT_BUILD}/" apps/termaxal_gui/pubspec.yaml
  rm -f apps/termaxal_gui/pubspec.yaml.bak
fi

# 4. Update apps/termaxal_gui/lib/services/update_service.dart
if [ -f apps/termaxal_gui/lib/services/update_service.dart ]; then
  sed -i.bak -E "s/static const String appVersion = '[^']+';/static const String appVersion = '${NEXT_VER}';/" apps/termaxal_gui/lib/services/update_service.dart
  rm -f apps/termaxal_gui/lib/services/update_service.dart.bak
fi

# 5. Update Cargo.lock via cargo check
echo "Updating Cargo.lock..."
cargo check --workspace --quiet >/dev/null 2>&1 || true

# 6. Git commit & push if git repository has origin
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
  git add Cargo.toml apps/termaxal_gui/pubspec.yaml apps/termaxal_gui/lib/services/update_service.dart
  git commit -m "chore(release): bump version to ${NEXT_VER}"
  if git remote | grep -q "origin"; then
    echo "Pushing version bump to origin/${CURRENT_BRANCH}..."
    git push origin "${CURRENT_BRANCH}"
  fi
fi

echo "Successfully bumped version to ${NEXT_VER}"
echo "$NEXT_VER"
