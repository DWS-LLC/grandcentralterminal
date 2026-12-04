#!/usr/bin/env bash
# gctnet (net/, Rust: iroh, post-quantum TLS, the relay) -> lib/libgctnet.a,
# which Package.swift links into Common.
#
# Usage: scripts/build-net.sh [rust target]   default: this machine
#   e.g. scripts/build-net.sh x86_64-unknown-linux-musl   (the static Linux gctd)
#
# Env: GCTNET_OUT  where the archive goes (default lib/libgctnet.a)
set -euo pipefail
cd "$(dirname "$0")/.."

TARGET="${1:-}"
OUT="${GCTNET_OUT:-lib/libgctnet.a}"

# rustup's default home: launchd jobs (the CI runner) don't get it on PATH.
CARGO_BIN="${CARGO_HOME:-$HOME/.cargo}/bin"
if ! command -v cargo >/dev/null 2>&1 && [ -x "$CARGO_BIN/cargo" ]; then
  export PATH="$CARGO_BIN:$PATH"
fi
command -v cargo >/dev/null 2>&1 || {
  echo "cargo not found: gctnet needs Rust (https://rustup.rs)"; exit 1; }

echo "== building gctnet ${TARGET:+($TARGET)} =="
if [ -n "$TARGET" ]; then
  cargo build --release --manifest-path net/Cargo.toml --target "$TARGET"
  BUILT="net/target/$TARGET/release/libgctnet.a"
else
  cargo build --release --manifest-path net/Cargo.toml
  BUILT="net/target/release/libgctnet.a"
fi

mkdir -p "$(dirname "$OUT")"
/bin/cp -f "$BUILT" "$OUT"
