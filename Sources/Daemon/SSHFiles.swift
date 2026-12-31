// PaneFiles for a pane sitting in a typed `ssh box`: no gctd there, only a
// POSIX shell, so each request is one small script over a second ssh.
//
//   get "src/a.png:12" ─► ssh box sh -c '…' ─► "<size> <mtime>\n<path>\n<bytes>"
//   put paste.png      ─► ssh box sh -c 'cat > …' ─► the path it landed at
//
// Chunks would each pay for a login, so the connections share one (ssh's own
// ControlMaster), yours if your ssh config sets one up.

import Foundation
import Common

private let sshPath = "/usr/bin/ssh"
private let newline = UInt8(ascii: "\n")

enum SSHFiles {
    private static let connectTimeoutSecs = 5
    private static let shareSecs = 60
    // Short on purpose: a unix socket path has ~100 bytes to live in.
    private static let socketDirPrefix = "/tmp/gct-ssh-"
    private static let noControlPath = "none"

    // Exit statuses: the scripts' own, and ssh's for "never got there".
    private static let notFound: Int32 = 3
    private static let unreadable: Int32 = 4
    private static let sshFailed: Int32 = 255

    // $1 offset, $2 length, $3 cwd ("" = home), then the names to try.
    private static let getScript = """
    off=$1; len=$2; cwd=$3; shift 3
    cd "${cwd:-$HOME}" 2>/dev/null || cd
    for p; do
      case $p in "~/"*) p=$HOME/${p#"~/"};; esac
      [ -f "$p" ] || continue
      [ -r "$p" ] || exit \(unreadable)
      case $p in /*) ;; *) p=$PWD/$p;; esac
      s=$(stat -Lc "%s %Y" "$p" 2>/dev/null || stat -Lf "%z %m" "$p") || exit \(unreadable)
      printf "%s\\n%s\\n" "$s" "$p"
      tail -c "+$((off + 1))" "$p" | head -c "$len"
      exit 0
    done
    exit \(notFound)
    """

    // $1 name. Private like PaneFiles' paste dir; the box's /tmp sweeps it.
    private static let putScript = """
    umask 077
    d=$(mktemp -d "${TMPDIR:-/tmp}/gct-paste-XXXXXX") && cat > "$d/$1" && printf "%s\\n" "$d/$1"
    """

    /// `cwd`: the far shell's, if it reports one (OSC 7). `localCwd`: ours,
    /// which the terminal may have glued onto a relative path it found here.
    static func serve(_ req: PaneFile, dest: String, cwd: String?, localCwd: String) -> FileReply {
        do {
            switch req.op {
            case .put:
                return try put(req, dest: dest)
            case .get:
                return try get(req, dest: dest, cwd: cwd, localCwd: localCwd)
            }
        } catch {
            return FileReply(reqID: req.reqID, error: "\(error)")
        }
    }

    private static func get(_ req: PaneFile, dest: String, cwd: String?, localCwd: String) throws -> FileReply {
        var names = PanePath.spellings(req.path)
        if req.path.hasPrefix(localCwd + "/") {
            names += PanePath.spellings(String(req.path.dropFirst(localCwd.count + 1)))
        }

        let args = ["\(req.offset ?? 0)", "\(PaneFileChunkBytes)", cwd ?? ""] + names
        let run = try run(getScript, args, on: dest)
        guard run.status == 0 else { throw PaneFileError(description: why(run.status, req.path, dest)) }

        // Two header lines, then bytes that may hold anything.
        let parts = run.out.split(separator: newline, maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let stat = String(data: parts[0], encoding: .utf8),
              let size = stat.split(separator: " ").first.flatMap({ UInt64($0) }),
              let path = String(data: parts[1], encoding: .utf8) else {
            throw PaneFileError(description: "\(dest) didn't answer with a file")
        }

        return FileReply(reqID: req.reqID, path: path, data: Data(parts[2]), size: size, stamp: stat)
    }

    private static func put(_ req: PaneFile, dest: String) throws -> FileReply {
        let run = try run(putScript, [PaneFiles.safeName(req.path)], on: dest, input: req.data ?? Data())
        let path = String(decoding: run.out, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard run.status == 0, !path.isEmpty else {
            throw PaneFileError(description: why(run.status, req.path, dest))
        }

        return FileReply(reqID: req.reqID, path: path)
    }

    private static func why(_ status: Int32, _ path: String, _ dest: String) -> String {
        switch status {
        case notFound: return "no such file on \(dest): \(path)"
        case unreadable: return "can't read \(path) on \(dest)"
        case sshFailed: return "ssh \(dest): no second login (key or agent auth only)"
        default: return "ssh \(dest): failed (\(status))"
        }
    }

    // MARK: ssh

    private static func run(_ script: String, _ args: [String], on dest: String,
                            input: Data? = nil) throws -> (status: Int32, out: Data) {
        let words = dest.split(whereSeparator: \.isWhitespace).map(String.init)
        // sshd hands one string to the login shell: quote for it.
        let command = (["sh", "-c", script, "gct"] + args).map(ShellWord.quote).joined(separator: " ")

        let p = Process()
        p.executableURL = URL(fileURLWithPath: sshPath)
        p.arguments = [
            "-T",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=\(connectTimeoutSecs)",
            "-o", "RemoteCommand=none",
        ] + sharing(words) + words + ["--", command]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice

        guard let input else {
            p.standardInput = FileHandle.nullDevice
            try p.run()
            return finish(p, out)
        }

        let feed = Pipe()
        p.standardInput = feed
        try p.run()
        DispatchQueue.global().async {
            try? feed.fileHandleForWriting.write(contentsOf: input)
            try? feed.fileHandleForWriting.close()
        }
        return finish(p, out)
    }

    private static func finish(_ p: Process, _ out: Pipe) -> (status: Int32, out: Data) {
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, data)
    }

    // Options that make the logins share a connection. None when the user's
    // config has a ControlPath: theirs may already be logged in, password and all.
    private static func sharing(_ dest: [String]) -> [String] {
        guard !hasOwnSharing(dest),
              let dir = try? PaneFiles.privateDir("\(socketDirPrefix)\(getuid())") else { return [] }

        return ["-o", "ControlMaster=auto", "-o", "ControlPath=\(dir)/%C", "-o", "ControlPersist=\(shareSecs)"]
    }

    // `ssh -G box` prints the config it would use, and connects to nothing.
    private static func hasOwnSharing(_ dest: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: sshPath)
        p.arguments = ["-G"] + dest
        let out = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }

        let config = String(decoding: finish(p, out).out, as: UTF8.self)
        return config.split(separator: "\n").contains {
            let words = $0.split(separator: " ", maxSplits: 1)
            return words.count == 2 && words[0] == "controlpath" && words[1] != noControlPath
        }
    }
}
