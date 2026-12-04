// How much of each coding agent's plan is used, from what the agents leave
// lying around. Only this file knows where; `gctd quota` sees Report.
//
//   claude   Claude Code hands rate_limits to its statusline command and
//            nowhere else, so `gctd agent statusline` keeps a copy:
//              <state dir>/quota/claude.json   {"asOf": …, "rate_limits": {…}}
//   codex    the newest token_count event in $CODEX_HOME/sessions/Y/M/D/
//            rollout-*.jsonl (ChatGPT sign-in only)
//
// Both are snapshots as of the agent's last reply; a window whose reset has
// passed reads as empty.

import Foundation

struct QuotaWindow {
    var label: String       // 5h, 7d, 30d
    var used: Double        // 0...1
    var resetsAt: Date?
}

struct QuotaReport {
    var agent: String
    var windows: [QuotaWindow]
    var asOf: Date
}

enum Quota {
    private static let claudeFile = "claude.json"
    private static let privateMode: Int16 = 0o600
    private static let privateDir: Int16 = 0o700
    // Claude's names for its windows, in the order shown.
    private static let claudeWindows = [("five_hour", "5h"), ("seven_day", "7d"), ("spend_limit", "spend")]

    private static let codexHomeEnv = "CODEX_HOME"
    private static let codexDir = ".codex"
    private static let sessionsDir = "sessions"
    private static let rolloutPrefix = "rollout-"
    private static let codexEvent = "\"token_count\""
    private static let codexLimit = "codex"
    private static let codexFilesTried = 5
    private static let tailBytes = 512 << 10
    private static let minutesPerHour = 60
    private static let minutesPerDay = 1440

    // MARK: Claude

    /// Keep the rate_limits of one statusline input. Quietly nothing when it
    /// has none (API key, or no reply yet this session).
    static func recordClaude(_ statusInput: Data, in dir: String) {
        guard let root = try? JSONSerialization.jsonObject(with: statusInput) as? [String: Any],
              let limits = root["rate_limits"] as? [String: Any], !limits.isEmpty else { return }

        let snapshot: [String: Any] = ["asOf": Date().timeIntervalSince1970, "rate_limits": limits]
        guard let data = try? JSONSerialization.data(withJSONObject: snapshot) else { return }

        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: privateDir])
        let path = dir + "/" + claudeFile
        let tmp = path + ".tmp"
        guard fm.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: privateMode]) else { return }
        _ = rename(tmp, path)
    }

    static func claude(in dir: String) -> QuotaReport? {
        guard let data = FileManager.default.contents(atPath: dir + "/" + claudeFile),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let limits = root["rate_limits"] as? [String: Any],
              let asOf = root["asOf"] as? Double else { return nil }

        let windows = claudeWindows.compactMap { key, label -> QuotaWindow? in
            guard let w = limits[key] as? [String: Any], let used = number(w["used_percentage"]) else { return nil }
            return window(label, used: used, resets: number(w["resets_at"]))
        }
        return windows.isEmpty ? nil : QuotaReport(agent: "claude", windows: windows, asOf: Date(timeIntervalSince1970: asOf))
    }

    // MARK: Codex

    static func codex() -> QuotaReport? {
        for file in newestRollouts() {
            if let r = codexReport(in: file) {
                return r
            }
        }
        return nil
    }

    // Newest first: the last few days' rollout files, by modification time.
    private static func newestRollouts() -> [String] {
        let env = ProcessInfo.processInfo.environment
        let home = env[codexHomeEnv] ?? NSHomeDirectory() + "/" + codexDir
        let fm = FileManager.default
        var files = [(String, Date)]()

        var days = [home + "/" + sessionsDir]
        for _ in 0..<3 {
            days = days.flatMap { dir in
                ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted(by: >).prefix(codexFilesTried).map { dir + "/" + $0 }
            }
        }
        for day in days {
            for name in (try? fm.contentsOfDirectory(atPath: day)) ?? [] where name.hasPrefix(rolloutPrefix) {
                let path = day + "/" + name
                let when = (try? fm.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? .distantPast
                files.append((path, when))
            }
        }
        return files.sorted { $0.1 > $1.1 }.prefix(codexFilesTried).map(\.0)
    }

    // The last token_count line of the main "codex" bucket that has windows.
    private static func codexReport(in path: String) -> QuotaReport? {
        guard let text = tail(path) else { return nil }
        let when = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? Date()

        for line in text.split(separator: "\n").reversed() where line.contains(codexEvent) {
            guard let root = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let payload = root["payload"] as? [String: Any],
                  let limits = payload["rate_limits"] as? [String: Any] else { continue }
            if let id = limits["limit_id"] as? String, id != codexLimit {
                continue
            }

            let windows = ["primary", "secondary"].compactMap { key -> QuotaWindow? in
                guard let w = limits[key] as? [String: Any], let used = number(w["used_percent"]),
                      let minutes = number(w["window_minutes"]) else { return nil }
                var resets = number(w["resets_at"])
                if resets == nil, let inSeconds = number(w["resets_in_seconds"]) {
                    resets = when.timeIntervalSince1970 + inSeconds
                }
                return window(label(minutes: Int(minutes)), used: used, resets: resets)
            }
            if !windows.isEmpty {
                return QuotaReport(agent: "codex", windows: windows, asOf: when)
            }
        }
        return nil
    }

    private static func tail(_ path: String) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }

        let end = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: end > UInt64(tailBytes) ? end - UInt64(tailBytes) : 0)
        let data = (try? h.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Shared

    // A reset in the past means the window started over: nothing used yet.
    private static func window(_ label: String, used percent: Double, resets: Double?) -> QuotaWindow {
        let at = resets.map { Date(timeIntervalSince1970: $0) }
        let over = at.map { $0 < Date() } ?? false
        return QuotaWindow(label: label, used: over ? 0 : percent / 100, resetsAt: over ? nil : at)
    }

    // 300 ─► 5h, 10080 ─► 7d.
    private static func label(minutes: Int) -> String {
        if minutes % minutesPerDay == 0 {
            return "\(minutes / minutesPerDay)d"
        }
        return "\(max(1, minutes / minutesPerHour))h"
    }

    // JSONSerialization hands numbers back as NSNumber on macOS, as Int or
    // Double on Linux.
    private static func number(_ v: Any?) -> Double? {
        if let d = v as? Double {
            return d
        }
        if let i = v as? Int {
            return Double(i)
        }
        return (v as? NSNumber)?.doubleValue
    }
}
