#!/usr/bin/env bash
set -euo pipefail

# Ensure we run from repository root
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

echo "=== Building Termaxal Linux Standalone CLI & GUI AIO ==="

DO_UPLOAD=0
BUMP_MODE="patch"
TAG=""
AUTO_BUMP=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --upload|--release)
      DO_UPLOAD=1
      if [[ $# -gt 1 && ! "$2" =~ ^-- ]]; then
        TAG="$2"
        shift
      fi
      shift
      ;;
    --bump|--auto-bump)
      AUTO_BUMP=1
      shift
      ;;
    --minor)
      BUMP_MODE="minor"
      shift
      ;;
    --patch)
      BUMP_MODE="patch"
      shift
      ;;
    *)
      if [[ -z "$TAG" && ! "$1" =~ ^-- ]]; then
        TAG="$1"
      fi
      shift
      ;;
  esac
done

# If uploading/releasing without a tag, or if tag already exists, auto-bump ahead
if [ "$DO_UPLOAD" = "1" ]; then
  if [ -z "$TAG" ]; then
    AUTO_BUMP=1
  else
    # Check if the requested tag already exists
    if git tag -l "$TAG" | grep -q "^${TAG}$" || (command -v gh >/dev/null 2>&1 && gh release view "$TAG" >/dev/null 2>&1); then
      echo "Notice: Tag $TAG already exists on GitHub / git. Auto-bumping ahead to prevent clobbering."
      AUTO_BUMP=1
    fi
  fi
fi

# Execute automatic version bump if requested or needed
if [ "$AUTO_BUMP" = "1" ]; then
  echo "[0/4] Auto-bumping version ahead (mode: $BUMP_MODE)..."
  NEXT_VER="$("$REPO_ROOT/scripts/bump_version.sh" "$BUMP_MODE" | tail -n 1)"
  TAG="v${NEXT_VER}"
  echo "Target release tag: $TAG"
fi

mkdir -p dist

# Per-build version metadata (after any bump, so it reflects the final commit)
unset TERMAXAL_BUILD_NUMBER TERMAXAL_COMMIT
source "$REPO_ROOT/scripts/version_info.sh"
echo "Build version: $TERMAXAL_FULL_VERSION"

# 1. Build Rust Release Binary (bundled into AppImage)
echo "[1/3] Building Rust Release Binary (termaxal & termaxald for AppImage bundle)..."
cargo build --release -p termaxal-cli

# 2. Build Flutter Linux Desktop GUI
echo "[2/3] Building Flutter Desktop Linux GUI..."
command -v flutter >/dev/null || { echo "Error: flutter not on PATH" >&2; exit 1; }
(
  cd apps/termaxal_gui
  flutter pub get
  flutter build linux --release \
    --build-name="$TERMAXAL_VERSION" \
    --build-number="$TERMAXAL_BUILD_NUMBER" \
    --dart-define=TERMAXAL_BUILD="$TERMAXAL_BUILD_NUMBER" \
    --dart-define=TERMAXAL_COMMIT="$TERMAXAL_COMMIT"
)
echo "$TERMAXAL_FULL_VERSION" > dist/.build

# 3. Package Linux Desktop GUI AppImage
echo "[3/3] Packaging Linux Desktop AppImage..."
APPDIR="build/linux/AppDir"
rm -rf "$APPDIR"
mkdir -p "$APPDIR"

cp -r apps/termaxal_gui/build/linux/x64/release/bundle/* "$APPDIR/"
cp apps/termaxal_gui/macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_256.png "$APPDIR/termaxal.png"

# Bundle termaxal CLI and termaxald daemon into the AppImage
cp target/release/termaxal "$APPDIR/termaxal"
cp target/release/termaxal "$APPDIR/termaxald"
chmod +x "$APPDIR/termaxal" "$APPDIR/termaxald"

cat << 'EOF' > "$APPDIR/termaxal.desktop"
[Desktop Entry]
Name=Termaxal
Comment=Terminal multiplexer, SSH tunnel manager & remote workstation
Exec=termaxal_gui
Icon=termaxal
Terminal=false
Type=Application
Categories=Utility;Development;Network;
EOF

cat << 'EOF' > "$APPDIR/AppRun"
#!/bin/sh
HERE="$(dirname "$(readlink -f "${0}")")"
export PATH="${HERE}:${PATH}"

# Auto-start termaxald in background if not already running
if [ -x "${HERE}/termaxal" ]; then
  "${HERE}/termaxal" daemon start >/dev/null 2>&1 || true
fi

exec "${HERE}/termaxal_gui" "$@"
EOF
chmod +x "$APPDIR/AppRun"

# Prefer appimagetool on PATH (agent-dev image); otherwise fetch it into build/ (gitignored).
APPIMAGETOOL="$(command -v appimagetool || true)"
if [ -z "$APPIMAGETOOL" ]; then
  TOOL_DIR="$REPO_ROOT/build/appimagetool"
  APPIMAGETOOL="$TOOL_DIR/squashfs-root/AppRun"
  if [ ! -x "$APPIMAGETOOL" ]; then
    mkdir -p "$TOOL_DIR"
    curl -fL -s https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-x86_64.AppImage -o "$TOOL_DIR/appimagetool"
    chmod +x "$TOOL_DIR/appimagetool"
    (cd "$TOOL_DIR" && ./appimagetool --appimage-extract > /dev/null)
  fi
fi

ARCH=x86_64 "$APPIMAGETOOL" "$APPDIR" dist/Termaxal-x86_64.AppImage
chmod +x dist/Termaxal-x86_64.AppImage
# Standalone CLI for machines without the GUI (`termaxal update` replaces it in place).
cp target/release/termaxal dist/termaxal-linux-x86_64
chmod +x dist/termaxal-linux-x86_64
"$REPO_ROOT/scripts/sign_dist.sh" "$REPO_ROOT/dist"

echo "=== Linux Build Complete (AppImage Only) ==="
ls -lh dist/Termaxal-x86_64.AppImage

# Publish to GitHub release if --upload or --release passed
if [ "$DO_UPLOAD" = "1" ]; then
  if [ -z "$TAG" ]; then
    CURRENT_VER=$(grep -E '^[[:space:]]*version[[:space:]]*=[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+"' Cargo.toml | head -n 1 | sed -E 's/.*"([0-9]+\.[0-9]+\.[0-9]+)".*/\1/')
    TAG="v${CURRENT_VER}"
  fi

  echo "Publishing Linux AppImage to GitHub Release: $TAG..."

  if gh release view "$TAG" >/dev/null 2>&1; then
    echo "Error: Release $TAG already exists on GitHub! Aborting upload to prevent clobbering existing release." >&2
    exit 1
  fi

  if [ ! -f dist/manifest.json ] || [ ! -f dist/manifest.sig ]; then
    echo "Error: dist/ has no signed manifest (see scripts/sign_dist.sh); clients would refuse this release." >&2
    exit 1
  fi
  gh release create "$TAG" \
    dist/Termaxal-x86_64.AppImage \
    dist/Termaxal-x86_64.AppImage.sig \
    dist/termaxal-linux-x86_64 \
    dist/manifest.json \
    dist/manifest.sig \
    dist/SHA256SUMS \
    --title "Termaxal $TAG" \
    --notes "Termaxal release $TAG (Linux x64 All-In-One GUI & Daemon AppImage) - Built locally (0 GitHub runner quota)" \
    --latest

  echo "Release $TAG uploaded successfully!"
fi
