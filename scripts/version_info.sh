#!/usr/bin/env bash
# Derive per-build version metadata from Cargo.toml + git, without touching any files.
#
#   TERMAXAL_VERSION       semver from Cargo.toml        e.g. 0.1.10
#   TERMAXAL_BUILD_NUMBER  commit count on HEAD          e.g. 215  (monotonic per branch)
#   TERMAXAL_COMMIT        short commit SHA (+ "-dirty") e.g. dd188a8-dirty
#   TERMAXAL_FULL_VERSION  combined                      e.g. 0.1.10+215.dd188a8
#
# Usage:  source scripts/version_info.sh      (exports the variables)
#         scripts/version_info.sh             (prints them as KEY=VALUE)
# Pre-set TERMAXAL_BUILD_NUMBER / TERMAXAL_COMMIT in the environment to override
# (e.g. for builds from a source tarball with no .git).

_vi_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

TERMAXAL_VERSION="$(grep -m1 -E '^[[:space:]]*version[[:space:]]*=[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+"' "$_vi_root/Cargo.toml" \
  | sed -E 's/.*"([0-9]+\.[0-9]+\.[0-9]+)".*/\1/')"

if [ -z "${TERMAXAL_BUILD_NUMBER:-}" ]; then
  TERMAXAL_BUILD_NUMBER="$(git -C "$_vi_root" rev-list --count HEAD 2>/dev/null || echo 0)"
fi

if [ -z "${TERMAXAL_COMMIT:-}" ]; then
  TERMAXAL_COMMIT="$(git -C "$_vi_root" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  if [ "$TERMAXAL_COMMIT" != "unknown" ] && [ -n "$(git -C "$_vi_root" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    TERMAXAL_COMMIT="${TERMAXAL_COMMIT}-dirty"
  fi
fi

TERMAXAL_FULL_VERSION="${TERMAXAL_VERSION}+${TERMAXAL_BUILD_NUMBER}.${TERMAXAL_COMMIT}"
export TERMAXAL_VERSION TERMAXAL_BUILD_NUMBER TERMAXAL_COMMIT TERMAXAL_FULL_VERSION
unset _vi_root

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  echo "TERMAXAL_VERSION=$TERMAXAL_VERSION"
  echo "TERMAXAL_BUILD_NUMBER=$TERMAXAL_BUILD_NUMBER"
  echo "TERMAXAL_COMMIT=$TERMAXAL_COMMIT"
  echo "TERMAXAL_FULL_VERSION=$TERMAXAL_FULL_VERSION"
fi
