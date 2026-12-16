#!/usr/bin/env bash
# Generates SHA-256 checksums and the Ed25519-signed update manifest
# (dist/manifest.json + dist/manifest.sig) for release artifacts in dist/.
#
# The manifest is what clients trust (crates/termaxal-cli/src/update/manifest.rs);
# it is signed with the offline key from `termaxal release keygen`
# (~/.config/termaxal/release-signing.key, override with TERMAXAL_RELEASE_KEY).
# The per-file HMAC .sig files are legacy, kept only so pre-0.1.11 clients can
# still update into this version; their key is public, so they prove nothing.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${1:-$REPO_ROOT/dist}"
SIGNING_KEY="${TERMAXAL_SIGNING_KEY:-termaxal-tailnet-release-authenticity-key-v1-99aebb}"

if [ ! -d "$DIST_DIR" ]; then
  echo "No dist directory at $DIST_DIR"
  exit 0
fi

# Notes for the termaxal-dist maintainer; not an artifact (name lacks the "termaxal" prefix).
cp "$REPO_ROOT/docs/DIST_SERVER.md" "$DIST_DIR/DIST_SERVER.md"

cd "$DIST_DIR"
rm -f SHA256SUMS manifest.json manifest.sig

for file in *; do
  [ -f "$file" ] || continue
  case "$file" in
    .*|*.sha256|*.sig|SHA256SUMS|manifest.json) continue ;;
  esac

  # Only sign canonical Termaxal release artifacts
  if [[ ! "$file" =~ ^[Tt]ermaxal ]]; then
    echo "Skipping non-Termaxal file: $file"
    continue
  fi

  HASH="$(sha256sum "$file" | awk '{print $1}')"
  echo "${HASH}  ${file}" > "${file}.sha256"
  echo "${HASH}  ${file}" >> SHA256SUMS

  # Legacy (pre-0.1.11 clients) message format: termaxal-auth-v1:<filename>:<sha256>
  MSG="termaxal-auth-v1:${file}:${HASH}"
  SIG="$(printf '%s' "$MSG" | openssl dgst -sha256 -hmac "$SIGNING_KEY" | awk '{print $NF}')"
  echo "$SIG" > "${file}.sig"
  echo "Signed $file -> sha256:${HASH:0:16}... sig:${SIG:0:16}..."
done

# --- Ed25519-signed update manifest -----------------------------------------
KEY="${TERMAXAL_RELEASE_KEY:-$HOME/.config/termaxal/release-signing.key}"
if [ ! -f "$KEY" ]; then
  echo "WARNING: no release signing key at $KEY: dist/ is NOT signed; clients will refuse it." >&2
  echo "         Create one on the release host with: termaxal release keygen" >&2
  exit 0
fi
# Version/build/commit of the tree being released (caller's exports win).
source "$REPO_ROOT/scripts/version_info.sh"
SIGN_ARGS=(--dist "$DIST_DIR" --key "$KEY" --version "$TERMAXAL_VERSION" --build "$TERMAXAL_BUILD_NUMBER" --commit "$TERMAXAL_COMMIT")
if [[ "$TERMAXAL_COMMIT" == *-dirty ]]; then
  if [ "${TERMAXAL_SIGN_DIRTY:-0}" != "1" ]; then
    echo "WARNING: build has uncommitted changes ($TERMAXAL_COMMIT); manifest NOT signed (set TERMAXAL_SIGN_DIRTY=1 to override)." >&2
    exit 0
  fi
  SIGN_ARGS+=(--allow-dirty)
fi
cd "$REPO_ROOT"
cargo run --quiet --release -p termaxal-cli -- release sign "${SIGN_ARGS[@]}"
# The deployed dist server reports this as /api/latest "version"; pre-0.1.11
# clients decide whether to update from that field alone.
echo "$TERMAXAL_VERSION" > "$DIST_DIR/.version"
