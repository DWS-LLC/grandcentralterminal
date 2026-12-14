#!/usr/bin/env bash
# Clones ghostty at the pinned commit and applies GCT's embedding patches.
set -euo pipefail
cd "$(dirname "$0")/.."

PIN="a3d8530d2fb3d4ccef551cd92f2267d2daa0c267"   # ghostty main (2026-11-30)

if [ ! -d vendor/ghostty ]; then
  git clone --depth 1 https://github.com/ghostty-org/ghostty.git vendor/ghostty
fi
PATCHES="$PWD/patches"
(
  cd vendor/ghostty
  current=$(git rev-parse HEAD 2>/dev/null || true)
  if [ "$current" != "$PIN" ]; then
    git fetch --depth 1 origin "$PIN"
    git checkout -q --detach "$PIN"
  fi
  # An existing checkout can have the external backend but lack newer
  # additions. Check each patch independently and fail on conflicts.
  for patch in "$PATCHES/libghostty-external-io.patch" "$PATCHES/libghostty-grid.patch"; do
    git apply --reverse --check "$patch" 2>/dev/null || git apply "$patch"
  done
)
