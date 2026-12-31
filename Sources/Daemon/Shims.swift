// `xdg-open`, `open` and $BROWSER for panes whose screen is on another
// machine: small scripts that hand the link to `gctd browse`, which hands it
// to the canvas.
//
//   gh auth login ─► $BROWSER url ─► gctd browse ─► daemon ─► canvas ─► your browser
//
// They live in the config dir, not next to the daemon: tools split $BROWSER on
// spaces, and "Application Support" has one.

import Foundation
import Common

enum Shims {
    private static let folder = "shims"
    private static let mode: Int16 = 0o755
    private static let browser = "gct-browse"
#if os(Linux)
    private static let names = ["xdg-open", "open", "sensible-browser", "x-www-browser", "www-browser"]
#else
    private static let names = ["open"]
#endif

    static var dir: String { PeerConfig.dir() + "/" + folder }
    static var browserPath: String { dir + "/" + browser }

    /// Written at launch; a file that already says this is left alone.
    static func install() {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for name in names + [browser] {
            let path = dir + "/" + name
            let body = Data("""
            #!/bin/sh
            # Written by gctd: opens links on the machine you're looking at.
            exec "$GCT_BIN_DIR/gctd" browse --as=\(name) "$@"

            """.utf8)
            guard fm.contents(atPath: path) != body else { continue }
            guard fm.createFile(atPath: path, contents: body, attributes: [.posixPermissions: mode]) else {
                log("can't write \(path): links won't open from remote panes")
                return
            }
        }
    }

    /// The real tool a shim stands in for, or nil. $BROWSER's stands in for
    /// whatever opens links on this system.
    static func real(_ shim: String, path: String) -> String? {
        let name = shim == browser ? names[0] : shim
        return path.split(separator: ":").map(String.init).filter { $0 != dir }
            .map { $0 + "/" + name }.first(where: FileManager.default.isExecutableFile)
    }
}
