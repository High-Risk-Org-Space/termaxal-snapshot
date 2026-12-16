#!/usr/bin/env bash
set -euo pipefail

# Ensure we run from repository root
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKTREE_DIR="$(dirname "$REPO_ROOT")/termaxal-build"
TARGET_REF="${1:-HEAD}"
TARGET_COMMIT="$(git -C "$REPO_ROOT" rev-parse "$TARGET_REF")"
DO_RELEASE="${2:-1}"
TAG_OVERRIDE="${3:-}"

echo "================================================================"
echo " Termaxal Background Builder (Linux AppImage + Android APK)"
echo " (Isolated worktree build - Zero GitHub Actions Quota Consumed)"
echo " Target Commit: $TARGET_COMMIT"
echo " Worktree Location: $WORKTREE_DIR"
if [ -n "$TAG_OVERRIDE" ]; then
  echo " Tag Override: $TAG_OVERRIDE"
fi
echo "================================================================"

# 0. Releasing without a tag override: if this version's tag is already taken,
#    bump in the main repo (on its branch) and build the bump commit. Bumping inside
#    the detached worktree would orphan the commit and fail to push.
if [ "$DO_RELEASE" = "1" ] && [ -z "$TAG_OVERRIDE" ]; then
  TARGET_VER="$(git -C "$REPO_ROOT" show "$TARGET_COMMIT:Cargo.toml" \
    | grep -m1 -E '^[[:space:]]*version[[:space:]]*=[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+"' \
    | sed -E 's/.*"([0-9]+\.[0-9]+\.[0-9]+)".*/\1/')"
  git -C "$REPO_ROOT" fetch --tags origin >/dev/null 2>&1 || true
  if git -C "$REPO_ROOT" rev-parse -q --verify "refs/tags/v${TARGET_VER}" >/dev/null \
     || (command -v gh >/dev/null 2>&1 && (cd "$REPO_ROOT" && gh release view "v${TARGET_VER}" >/dev/null 2>&1)); then
    if [ "$TARGET_COMMIT" != "$(git -C "$REPO_ROOT" rev-parse HEAD)" ]; then
      echo "Error: v${TARGET_VER} is already released and $TARGET_REF is not the main repo's HEAD." >&2
      echo "       Pass a tag override, or release from the branch tip so it can be bumped." >&2
      exit 1
    fi
    echo "v${TARGET_VER} already exists; bumping version in main repo..."
    TERMAXAL_AUTOBUILD=0 "$REPO_ROOT/scripts/bump_version.sh" patch
    TARGET_COMMIT="$(git -C "$REPO_ROOT" rev-parse HEAD)"
    echo "New target commit: $TARGET_COMMIT"
  fi
fi

# 1. Ensure worktree exists and is cleanly synced to target commit
if [ ! -d "$WORKTREE_DIR/.git" ] && [ ! -f "$WORKTREE_DIR/.git" ]; then
  echo "Creating isolated worktree at $WORKTREE_DIR..."
  git -C "$REPO_ROOT" worktree add --detach "$WORKTREE_DIR" "$TARGET_COMMIT"
else
  echo "Syncing worktree to $TARGET_COMMIT..."
  git -C "$WORKTREE_DIR" checkout -f "$TARGET_COMMIT"
  git -C "$WORKTREE_DIR" reset --hard "$TARGET_COMMIT"
fi

# 2. Extract or apply version
if [ -n "$TAG_OVERRIDE" ]; then
  TAG="$TAG_OVERRIDE"
  VERSION="${TAG#v}"
  sed -i.bak -E "s/version = \"[0-9]+\.[0-9]+\.[0-9]+\"/version = \"${VERSION}\"/" "$WORKTREE_DIR/Cargo.toml"
  rm -f "$WORKTREE_DIR/Cargo.toml.bak"
  if [ -f "$WORKTREE_DIR/apps/termaxal_gui/pubspec.yaml" ]; then
    sed -i.bak -E "s/^[[:space:]]*version:[[:space:]]*.+/version: ${VERSION}+1/" "$WORKTREE_DIR/apps/termaxal_gui/pubspec.yaml"
    rm -f "$WORKTREE_DIR/apps/termaxal_gui/pubspec.yaml.bak"
  fi
  if [ -f "$WORKTREE_DIR/apps/termaxal_gui/lib/services/update_service.dart" ]; then
    sed -i.bak -E "s/static const String appVersion = '[^']+';/static const String appVersion = '${VERSION}';/" "$WORKTREE_DIR/apps/termaxal_gui/lib/services/update_service.dart"
    rm -f "$WORKTREE_DIR/apps/termaxal_gui/lib/services/update_service.dart.bak"
  fi
else
  VERSION=$(grep -E '^[[:space:]]*version[[:space:]]*=[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+"' "$WORKTREE_DIR/Cargo.toml" | head -n 1 | sed -E 's/.*"([0-9]+\.[0-9]+\.[0-9]+)".*/\1/')
  TAG="v${VERSION}"
fi
echo "Building version: $VERSION (Tag: $TAG)"

# 3. Run Linux AppImage + Android ARM64 APK Builds inside worktree
cd "$WORKTREE_DIR"
mkdir -p "$WORKTREE_DIR/dist"
find "$WORKTREE_DIR/dist" -maxdepth 1 -type f ! -name '.*' ! -name 'DIST_SERVER.md' -delete

# A CMake cache from a worktree that used to live at another path aborts the
# Flutter build ("CMakeCache.txt directory ... is different"); drop it.
CMAKE_CACHE="apps/termaxal_gui/build/linux/x64/release/CMakeCache.txt"
if [ -f "$CMAKE_CACHE" ] && ! grep -q "^CMAKE_CACHEFILE_DIR:INTERNAL=$WORKTREE_DIR/" "$CMAKE_CACHE"; then
  echo "Removing stale Flutter Linux build cache (worktree moved)..."
  rm -rf apps/termaxal_gui/build/linux
fi

./scripts/build_linux.sh

if [ "${TERMAXAL_AUTOBUILD_ANDROID:-1}" != "0" ]; then
  ./scripts/build_android.sh
fi

# Re-sign once over all produced artifacts (AppImage, CLI, Android APK)
./scripts/sign_dist.sh "$WORKTREE_DIR/dist"

# 4. Copy produced artifacts back to main repo's dist/
#    dist/ is served live, so each file lands via copy-to-temp + atomic rename:
#    artifacts first, then checksums and the signed manifest, then the dotfile
#    version markers (.version is what the dist server reports to old clients).
mkdir -p "$REPO_ROOT/dist"
publish_file() {
  local src="$1" name
  name="$(basename "$src")"
  cp -f "$src" "$REPO_ROOT/dist/.${name}.publishing"
  mv -f "$REPO_ROOT/dist/.${name}.publishing" "$REPO_ROOT/dist/${name}"
}
for f in "$WORKTREE_DIR/dist/"*; do
  [ -f "$f" ] || continue
  case "$(basename "$f")" in
    manifest.json|manifest.sig|SHA256SUMS) ;;
    *) publish_file "$f" ;;
  esac
done
for f in SHA256SUMS manifest.json manifest.sig .build .version; do
  if [ -f "$WORKTREE_DIR/dist/$f" ]; then publish_file "$WORKTREE_DIR/dist/$f"; fi
done

# 5. Publish to GitHub Release if DO_RELEASE=1 (zero GitHub Actions runner quota)
if [ "$DO_RELEASE" = "1" ]; then
  echo "Publishing Linux AppImage & Android APK to GitHub Release: $TAG..."
  if gh release view "$TAG" >/dev/null 2>&1; then
    echo "Error: Release $TAG already exists on GitHub! Aborting upload to prevent clobbering existing release." >&2
    exit 1
  fi
  if [ ! -f "$WORKTREE_DIR/dist/manifest.json" ] || [ ! -f "$WORKTREE_DIR/dist/manifest.sig" ]; then
    echo "Error: dist/ has no signed manifest (see scripts/sign_dist.sh); clients would refuse this release." >&2
    exit 1
  fi
  ASSETS=(
    "$WORKTREE_DIR/dist/Termaxal-x86_64.AppImage"
    "$WORKTREE_DIR/dist/Termaxal-x86_64.AppImage.sig"
    "$WORKTREE_DIR/dist/termaxal-linux-x86_64"
    "$WORKTREE_DIR/dist/manifest.json"
    "$WORKTREE_DIR/dist/manifest.sig"
    "$WORKTREE_DIR/dist/SHA256SUMS"
  )
  if [ -f "$WORKTREE_DIR/dist/termaxal-gui-android.apk" ]; then
    ASSETS+=("$WORKTREE_DIR/dist/termaxal-gui-android.apk")
    [ -f "$WORKTREE_DIR/dist/termaxal-gui-android.apk.sig" ] && ASSETS+=("$WORKTREE_DIR/dist/termaxal-gui-android.apk.sig")
  fi
  gh release create "$TAG" "${ASSETS[@]}" \
    --title "Termaxal $TAG" \
    --notes "Termaxal release $TAG (Linux x64 AppImage + CLI & Android arm64-v8a APK) - Built locally (0 GitHub runner quota)" \
    --latest
fi

echo "================================================================"
echo " Background Build & Publish Complete: $TAG"
echo "================================================================"
