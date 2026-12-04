#!/usr/bin/env bash
# Builds the Linux gctd + ptyexec on a remote host via a Swift container,
# then deploys them to ~/gct-remote/bin (+ Swift runtime in ~/gct-remote/lib).
#
# Usage: scripts/build-remote.sh <host> [port]
#   host:  ssh target (e.g. dubey@192.168.1.38)
#   port:  UDP port the daemon will serve gctnet on (default 7420)
#
# The daemon runs with: LD_LIBRARY_PATH=~/gct-remote/lib \
#   ~/gct-remote/bin/gctd --port=<port>
# State defaults to ~/.config/gct (GCT_HOME/GCT_STATE/GCT_PID override).
#
# Prereqs on the remote: podman, ssh access. No Swift or Rust toolchain
# needed anywhere: Swift builds inside docker.io/library/swift:6.4, gctnet
# (net/, Rust) inside docker.io/library/rust.
set -euo pipefail

HOST="${1:?usage: build-remote.sh <host> [port]}"
PORT="${2:-7420}"
RUST_IMAGE=docker.io/library/rust:1

cd "$(dirname "$0")/.."
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

mkdir -p "$STAGE/Sources"
cp -r Sources/Common Sources/Daemon Sources/ProcInfo Sources/CLua Sources/PtyExec Sources/CGCTNet "$STAGE/Sources/"
mkdir -p "$STAGE/net" "$STAGE/scripts"
cp -r net/src net/web net/Cargo.toml net/Cargo.lock "$STAGE/net/"
cp scripts/build-net.sh "$STAGE/scripts/"
cat > "$STAGE/Package.swift" <<'EOF'
// swift-tools-version:5.10
import PackageDescription

let manifestPath = #filePath
let root = String(manifestPath[..<manifestPath.firstRange(of: "/Package.swift")!.lowerBound])

let package = Package(
    name: "GCTRemote",
    targets: [
        .target(name: "ProcInfo", path: "Sources/ProcInfo"),
        .target(name: "CLua", path: "Sources/CLua", cSettings: [.define("LUA_USE_POSIX")]),
        // gctnet (net/, Rust), built to lib/libgctnet.a before swift runs.
        .systemLibrary(name: "CGCTNet", path: "Sources/CGCTNet"),
        .target(name: "Common", dependencies: ["CGCTNet"], path: "Sources/Common",
                linkerSettings: [.unsafeFlags(["-L\(root)/lib"])]),
        .executableTarget(
            name: "gctd",
            dependencies: ["Common", "ProcInfo", "CLua"],
            path: "Sources/Daemon"
        ),
        .executableTarget(
            name: "ptyexec",
            path: "Sources/PtyExec"
        ),
    ]
)
EOF

echo "== syncing sources to $HOST =="
ssh "$HOST" 'mkdir -p ~/gct-remote/build'
scp -rq "$STAGE/Sources" "$STAGE/net" "$STAGE/scripts" "$STAGE/Package.swift" "$HOST:~/gct-remote/build-tmp" 2>/dev/null || {
    # scp fallback: tar pipe (mixed scp/sftp servers)
    tar -cf - -C "$STAGE" Sources net scripts Package.swift | ssh "$HOST" 'rm -rf ~/gct-remote/build-tmp && mkdir -p ~/gct-remote/build-tmp && tar -xf - -C ~/gct-remote/build-tmp'
}
ssh "$HOST" 'rm -rf ~/gct-remote/build && mv ~/gct-remote/build-tmp ~/gct-remote/build'

# The cargo cache outlives the build dir: iroh and aws-lc are slow from cold.
echo "== building gctnet (Rust container) =="
ssh "$HOST" 'mkdir -p ~/gct-remote/cargo && cd ~/gct-remote/build && podman run --rm -v .:/work -v ~/gct-remote/cargo:/usr/local/cargo/registry -w /work '"$RUST_IMAGE"' scripts/build-net.sh 2>&1 | tail -2'

echo "== building (Swift 6.4 container) =="
ssh "$HOST" 'cd ~/gct-remote/build && podman run --rm -v .:/work -w /work docker.io/library/swift:6.4 swift build -c release 2>&1 | tail -2'

echo "== deploying ~/gct-remote/bin + lib =="
ssh "$HOST" 'mkdir -p ~/gct-remote/bin ~/gct-remote/lib
  cp ~/gct-remote/build/.build/out/Products/Release-linux-*/gctd ~/gct-remote/build/.build/out/Products/Release-linux-*/ptyexec ~/gct-remote/bin/
  chmod +x ~/gct-remote/bin/gctd ~/gct-remote/bin/ptyexec'
# Swift runtime libs (dynamic link): extract once from the container.
ssh "$HOST" 'podman run --rm -v ~/gct-remote/lib:/out docker.io/library/swift:6.4 bash -c "cp /usr/lib/swift/linux/*.so* /out/ 2>/dev/null; ls /out/*.so | wc -l"'

echo "ready on $HOST:"
echo "  LD_LIBRARY_PATH=\$HOME/gct-remote/lib \$HOME/gct-remote/bin/gctd --port=$PORT"
echo "  then there: gctd token rotate; gctd ticket"
echo "  canvas: [host.<name>] ticket=\"gct1…\" token=\"…\"   (or just ssh=\"$HOST\")"
