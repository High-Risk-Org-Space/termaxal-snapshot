#!/usr/bin/env bash
set -euo pipefail

# Ensure we run from repository root
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

TAG="${1:-}"
TITLE="${2:-}"

# Auto-bump if no tag specified or if tag already exists
if [ -z "$TAG" ] || git tag -l "$TAG" | grep -q "^${TAG}$" || (command -v gh >/dev/null 2>&1 && gh release view "$TAG" >/dev/null 2>&1); then
  echo "Notice: Tag is either omitted or already exists on GitHub/git. Auto-bumping version ahead..."
  NEXT_VER="$(TERMAXAL_AUTOBUILD=0 "$REPO_ROOT/scripts/bump_version.sh" patch | tail -n 1)"
  TAG="v${NEXT_VER}"
fi

TITLE="${TITLE:-Termaxal $TAG}"

echo "================================================================"
echo " Starting Local Build & Secure Release for: $TAG"
echo " (Zero GitHub Actions Minutes Consumed - Local Runner Only)"
echo " Target Scope: Linux x64 AppImage + CLI & Android arm64-v8a APK"
echo "================================================================"

# 1. Clean dist
mkdir -p dist
# Keep DIST_SERVER.md (maintainer notes, refreshed by sign_dist.sh)
find dist -maxdepth 1 -type f ! -name '.*' ! -name 'DIST_SERVER.md' -delete

# 2. Build Linux AppImage + Android ARM64 APK (without uploading from sub-scripts)
./scripts/build_linux.sh
./scripts/build_android.sh

# Version marker for termaxal-dist (dotfile: not listed as an artifact; dist/ is mounted alone)
grep -m1 -E "^version *=" Cargo.toml | cut -d\" -f2 > dist/.version

# 3. Generate SHA256SUMS & Authenticity Signatures (.sig)
echo "=== Generating SHA256SUMS & Authenticity Signatures ==="
./scripts/sign_dist.sh "$REPO_ROOT/dist"

echo "=== Release Artifacts Prepared in dist/ ==="
ls -lh dist/

# 4. Check if tag/release exists on GitHub - NEVER clobber
echo "=== Publishing to Private GitHub Release: $TAG ==="
if gh release view "$TAG" >/dev/null 2>&1; then
  echo "Error: Release $TAG already exists on GitHub! Refusing to clobber existing release." >&2
  exit 1
else
  echo "Creating new release $TAG..."
  if [ ! -f dist/manifest.json ] || [ ! -f dist/manifest.sig ]; then
    echo "Error: dist/ has no signed manifest (see scripts/sign_dist.sh); clients would refuse this release." >&2
    exit 1
  fi
  gh release create "$TAG" \
    dist/Termaxal-x86_64.AppImage \
    dist/Termaxal-x86_64.AppImage.sig \
    dist/termaxal-linux-x86_64 \
    dist/termaxal-gui-android.apk \
    dist/termaxal-gui-android.apk.sig \
    dist/manifest.json \
    dist/manifest.sig \
    dist/SHA256SUMS \
    --title "$TITLE" \
    --notes "Automated local build for target architectures:
- Linux x64 GUI & Daemon AppImage: \`Termaxal-x86_64.AppImage\`
- Standalone Linux x64 CLI: \`termaxal-linux-x86_64\`
- Android arm64-v8a APK: \`termaxal-gui-android.apk\`
- Signed update manifest: \`manifest.json\` + \`manifest.sig\` (Ed25519)
- Checksums: \`SHA256SUMS\`

Built securely locally with 0 GitHub Actions runner quota." \
    --latest
fi

echo "================================================================"
echo " Release $TAG published successfully to private repository!"
echo " URL: $(gh release view "$TAG" --json url -q .url)"
echo "================================================================"
