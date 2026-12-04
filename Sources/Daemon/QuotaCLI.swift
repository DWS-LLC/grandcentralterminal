// `gctd quota`: how much of each coding agent's plan is gone, live. Made for
// a HUD (the stock `quota` plugin), fine in any pane.
//
//   claude 5h  ███████░░░░░░░  48%  2h 10m
//          7d  ███░░░░░░░░░░░  21%  4d 3h
//   codex  5h  ██░░░░░░░░░░░░  12%  3h 2m
//
// `gctd agent statusline` is the tap Claude Code needs: its statusline input
// is the only place it says how much is used. See Quota.swift.

import Foundation

private let quotaUsage = "quota [--once]"
private let statuslineUsage = "agent statusline [your statusline command...]"
private let refreshSeconds = 30.0
private let firstFrameSeconds = 0.1
private let agentWidth = 7
private let labelWidth = 4
private let figureWidth = 14
private let minBar = 4
private let shell = "/bin/sh"

private let claudeHint = "no data: point Claude Code's statusLine at `gctd agent statusline`"
private let codexHint = "no data: Codex reports it after a reply, signed in with ChatGPT"

private var quotaDir: String {
    (statePath as NSString).deletingLastPathComponent + "/quota"
}

func runQuota(_ rest: [String]) -> Never {
    if rest == ["--once"] {
        printQuota()
    }
    guard rest.isEmpty else { bad(quotaUsage) }

    LiveScreen().run(first: firstFrameSeconds, every: refreshSeconds) { _ in quotaFrame() }
}

private func reports() -> [(agent: String, report: QuotaReport?, hint: String)] {
    [("claude", Quota.claude(in: quotaDir), claudeHint), ("codex", Quota.codex(), codexHint)]
}

// claude 5h 48% (2h 10m) · 7d 21% (4d 3h)
private func printQuota() -> Never {
    for (agent, report, _) in reports() {
        guard let report else {
            print("\(agent) -")
            continue
        }
        let parts = report.windows.map { w in
            "\(w.label) \(Draw.percent(w.used))" + (w.resetsAt.map { " (\(Draw.span($0.timeIntervalSinceNow)))" } ?? "")
        }
        print("\(agent) " + parts.joined(separator: " · "))
    }
    exit(0)
}

private func quotaFrame() -> [String] {
    let cols = Draw.size().cols
    let barWidth = max(minBar, cols - agentWidth - labelWidth - figureWidth - 2)
    var lines = [Draw.paint("agent quota", .bold), ""]
    var ages = [String]()

    for (agent, report, hint) in reports() {
        let name = agent.padding(toLength: agentWidth, withPad: " ", startingAt: 0)
        guard let report else {
            lines.append(Draw.paint(name, .bold) + Draw.paint(hint, .dim))
            lines.append("")
            continue
        }

        for (i, w) in report.windows.enumerated() {
            let who = i == 0 ? Draw.paint(name, .bold) : String(repeating: " ", count: agentWidth)
            let label = w.label.padding(toLength: labelWidth, withPad: " ", startingAt: 0)
            let figure = Draw.percent(w.used).padding(toLength: 5, withPad: " ", startingAt: 0)
                + (w.resetsAt.map { Draw.span($0.timeIntervalSinceNow) } ?? "")
            lines.append(who + label + Draw.colored(Draw.bar(w.used, barWidth), level: w.used) + " " + figure)
        }
        lines.append("")
        ages.append("\(agent) \(Draw.span(-report.asOf.timeIntervalSinceNow)) ago")
    }

    if !ages.isEmpty {
        lines.append(Draw.paint("as of " + ages.joined(separator: " · "), .dim))
    }
    return lines
}

// Claude Code's statusLine: keep its rate_limits for `gctd quota`, then
// print what your own statusline command prints (given one), or a short
// line of ours.
//
//   "statusLine": {"type": "command", "command": "gctd agent statusline ~/.claude/statusline.sh"}
func agentStatusline(_ rest: [String]) -> Never {
    if rest.first == "-h" || rest.first == "--help" {
        bad(statuslineUsage)
    }
    let input = FileHandle.standardInput.readDataToEndOfFile()
    Quota.recordClaude(input, in: quotaDir)

    guard !rest.isEmpty else {
        print(ownStatusline(input))
        exit(0)
    }
    exit(passThrough(input, command: rest.joined(separator: " ")))
}

// Theirs: same stdin, their stdout, their status.
private func passThrough(_ input: Data, command: String) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: shell)
    p.arguments = ["-c", command]
    let stdin = Pipe()
    p.standardInput = stdin
    p.standardOutput = FileHandle.standardOutput
    p.standardError = FileHandle.standardError

    do {
        try p.run()
    } catch {
        fputs("gctd: \(command): \(error.localizedDescription)\n", stderr)
        return CLIExit.failed.rawValue
    }
    stdin.fileHandleForWriting.write(input)
    try? stdin.fileHandleForWriting.close()
    p.waitUntilExit()
    return p.terminationStatus
}

// Ours: model · 5h 48% · 7d 21%.
private func ownStatusline(_ input: Data) -> String {
    let root = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any]
    let model = (root?["model"] as? [String: Any])?["display_name"] as? String

    var parts = model.map { [$0] } ?? []
    if let report = Quota.claude(in: quotaDir) {
        parts += report.windows.map { "\($0.label) \(Draw.percent($0.used))" }
    }
    return parts.joined(separator: " · ")
}
