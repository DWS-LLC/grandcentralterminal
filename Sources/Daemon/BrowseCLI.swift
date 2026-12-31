// `gctd browse <url | file>`: open it on the machine showing this pane.
// What the shims (Shims.swift) run, and handy by hand.

import Foundation
import Common

private let browseUsage = "browse <url | file>   (from inside a pane)"
private let shimFlag = "--as="
private let staleBrowse = "daemon predates browse (proto < \(ReachProtoVersion)); relaunch the app to refresh it"

func runBrowse(_ rest: [String]) -> Never {
    // Set by a shim: the tool it stands in for, which gets anything not ours.
    let tool = rest.first.flatMap { $0.hasPrefix(shimFlag) ? String($0.dropFirst(shimFlag.count)) : nil }
    let words = tool == nil ? rest : Array(rest.dropFirst())

    // `open -a Safari x` means that Mac's Safari: flags are never ours.
    guard words.count == 1, let word = words.first, !word.hasPrefix("-"), let link = browsable(word) else {
        handBack(tool, words, browseUsage, .usage)
    }
    guard let raw = env["GCT_PANE_ID"], let id = PaneID(string: raw), let c = GCTClient() else {
        handBack(tool, words, "not in a pane, or no daemon", .unreachable)
    }
    guard let w = c.welcome(), w.version >= ReachProtoVersion else {
        handBack(tool, words, staleBrowse, .failed)
    }

    _ = c.conn.send(tag: .openLink, json: OpenLink(id: id, link: link))
    while let f = c.nextReply() {
        switch f.tag {
        case .linkTaken:
            exit(CLIExit.ok.rawValue)
        case .errorReply:
            let e: ErrorReply? = f.decode()
            handBack(tool, words, e?.message ?? "refused", .failed)
        default:
            continue
        }
    }
    handBack(tool, words, "no reply from daemon", .unreachable)
}

// An http(s) URL as is, a file as its absolute path; nil for anything else.
private func browsable(_ word: String) -> String? {
    switch PaneLink.parse(word) {
    case .url(let url):
        return PaneLink.isWeb(url) ? word : nil
    case .path(let path):
        let full = URL(fileURLWithPath: path).standardizedFileURL.path
        return FileManager.default.fileExists(atPath: full) ? full : nil
    }
}

// Not a link we can carry, or nobody watching: run the real tool if the box
// has one, else say why.
private func handBack(_ tool: String?, _ words: [String], _ why: String, _ code: CLIExit) -> Never {
    guard let tool, let real = Shims.real(tool, path: env["PATH"] ?? "") else { die(why, code) }

    var argv: [UnsafeMutablePointer<CChar>?] = ([real] + words).map { strdup($0) }
    argv.append(nil)
    execv(real, &argv)
    die("\(real): \(String(cString: strerror(errno)))")
}
