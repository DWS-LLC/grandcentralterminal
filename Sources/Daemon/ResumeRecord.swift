// Program Resume (OSC 7577) state kept per pane: the command a program
// reported, which brings it back when the daemon restarts. Mutated only
// under the server lock; persisted in state.json (the argv may hold
// secrets, so that file is 0600).

import Foundation
import Common
import ProcInfo

struct ResumeRecord: Codable, Sendable, Equatable {
    var pane: PaneID
    // Program that reported (the pid the record is cleared with).
    var owner: Int32
    var argv: [String]
    var cwd: String
    // True when the report sent `cwd`: the program said that directory
    // matters, so a missing directory means no resume.
    var cwdKeyed: Bool
}

enum ResumeGrace {
    // An owner that exited this recently still counts as running: at
    // logout the program can exit just before the daemon does.
    static let ownerExit: TimeInterval = 2
}

enum ResumeProcess {
    static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    // Working directory of a process, read from the OS.
    static func cwd(of pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_cwd(pid, &buf, 4096) > 0 else { return nil }
        return String(cString: buf)
    }
}
