#!/usr/bin/env bash
set -euo pipefail

# Ensure we run from repository root
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

echo "=== Building Termaxal Android APK (arm64-v8a) ==="

mkdir -p dist

# Toolchains come from the environment (the agent-dev image sets these).
: "${JAVA_HOME:?JAVA_HOME must point to a JDK 17}"
: "${ANDROID_HOME:?ANDROID_HOME must point to the Android SDK}"
export PATH="$JAVA_HOME/bin:$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools:$PATH"
command -v flutter >/dev/null || { echo "Error: flutter not on PATH" >&2; exit 1; }

export GRADLE_OPTS="-Xmx600m -XX:MaxMetaspaceSize=384m -XX:+UseSerialGC"

# Per-build version metadata (versionCode = commit count, so it only ever increases)
unset TERMAXAL_BUILD_NUMBER TERMAXAL_COMMIT
source "$REPO_ROOT/scripts/version_info.sh"
echo "Build version: $TERMAXAL_FULL_VERSION"

# 1. Cross-compile embedded Rust daemon (libtermaxal_core.so) for aarch64-linux-android (arm64-v8a)
NDK_DIR="$(ls -d "$ANDROID_HOME/ndk/"* 2>/dev/null | sort -V | tail -n 1 || true)"
if [ -z "$NDK_DIR" ] || [ ! -d "$NDK_DIR" ]; then
  echo "Error: Android NDK not found under $ANDROID_HOME/ndk/" >&2
  exit 1
fi
NDK_BIN="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$NDK_BIN/aarch64-linux-android24-clang"
export CC_aarch64_linux_android="$NDK_BIN/aarch64-linux-android24-clang"
export AR_aarch64_linux_android="$NDK_BIN/llvm-ar"

if ! rustup target list --installed | grep -q "^aarch64-linux-android$"; then
  rustup target add aarch64-linux-android
fi

echo "[1/2] Cross-compiling libtermaxal_core.so (aarch64-linux-android)..."
cargo build --release --target aarch64-linux-android -p termaxal-core

JNI_DIR="apps/termaxal_gui/android/app/src/main/jniLibs/arm64-v8a"
mkdir -p "$JNI_DIR"
cp target/aarch64-linux-android/release/libtermaxal_core.so "$JNI_DIR/libtermaxal_core.so"
if [ -x "$NDK_BIN/llvm-strip" ]; then
  "$NDK_BIN/llvm-strip" --strip-unneeded "$JNI_DIR/libtermaxal_core.so" || true
fi
echo "Bundled $JNI_DIR/libtermaxal_core.so ($(du -h "$JNI_DIR/libtermaxal_core.so" | cut -f1))"

echo "[2/2] Building Flutter Android APK (arm64-v8a)..."
(
  cd apps/termaxal_gui
  flutter pub get
  flutter build apk --release --target-platform android-arm64 \
    --build-name="$TERMAXAL_VERSION" \
    --build-number="$TERMAXAL_BUILD_NUMBER" \
    --dart-define=TERMAXAL_BUILD="$TERMAXAL_BUILD_NUMBER" \
    --dart-define=TERMAXAL_COMMIT="$TERMAXAL_COMMIT"
)

APK_SRC="apps/termaxal_gui/build/app/outputs/flutter-apk/app-release.apk"
if [ -f "$APK_SRC" ]; then
  cp "$APK_SRC" dist/termaxal-gui-android.apk
  "$REPO_ROOT/scripts/sign_dist.sh" "$REPO_ROOT/dist"
  echo "Android APK built & signed successfully: dist/termaxal-gui-android.apk ($(du -h dist/termaxal-gui-android.apk | cut -f1))"
else
  echo "Error: APK not found at $APK_SRC" >&2
  exit 1
fi

# Optional upload to GitHub release if --upload <tag> passed
if [[ "${1:-}" == "--upload" && -n "${2:-}" ]]; then
  TAG="$2"
  echo "Uploading Android APK to GitHub Release: $TAG..."
  rm -f /tmp/SHA256SUMS
  if gh release download "$TAG" -p "SHA256SUMS" -D /tmp 2>/dev/null; then
    cat dist/termaxal-gui-android.apk.sha256 | sed 's|dist/||' >> /tmp/SHA256SUMS
    sort -u -k2 -o dist/SHA256SUMS /tmp/SHA256SUMS
  else
    cat dist/termaxal-gui-android.apk.sha256 | sed 's|dist/||' > dist/SHA256SUMS
  fi
  # sign_dist.sh re-signed the manifest over everything in dist/ (APK included).
  gh release upload "$TAG" dist/termaxal-gui-android.apk dist/SHA256SUMS dist/manifest.json dist/manifest.sig --clobber
  echo "Uploaded successfully!"
fi
