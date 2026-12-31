// [host.<name>] tables of config.toml: the machines this one can reach.
// The canvas reads them for its session list and colors, gctd for its peer
// links, so both parse them here.

import Foundation

// `forward` in [host.<name>]: when a port there gets a tunnel here.
public enum PortForwarding: String, Sendable {
    case click  // when you open a link to it
    case auto   // as soon as a pane's program listens on it
}

public struct PeerHost: Equatable, Sendable {
    public var name: String    // [host.<name>] label
    public var ticket: String  // "gct1…" from `gctd ticket` there: an iroh link
    public var token: String
    public var ssh: String     // ssh destination for `gctd bridge`, when there's no ticket

    public var forward: PortForwarding

    public init(name: String, ticket: String = "", token: String = "", ssh: String = "",
                forward: PortForwarding = .click) {
        self.name = name; self.ticket = ticket; self.token = token; self.ssh = ssh
        self.forward = forward
    }

    // What a link to this host asks its daemon for.
    public var wants: Set<ClientWant> {
        forward == .auto ? [.links, .ports] : [.links]
    }

    public var address: RemoteAddress? {
        ticket.isEmpty ? (ssh.isEmpty ? nil : .ssh(ssh)) : .ticket(ticket)
    }
}

public enum PeerConfig {
    private static let hostPrefix = "host."
    private static let relayPrefix = "relay."
    private static let nameChars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")

    public enum WriteError: Error {
        case badName
    }

    /// GCT_CONFIG_DIR swaps the whole dir (test/demo instances); else
    /// $HOME/.config/gct on both platforms.
    public static func dir() -> String {
        let env = ProcessInfo.processInfo.environment
        if let d = env["GCT_CONFIG_DIR"], !d.isEmpty {
            return d
        }

        let home = env["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        return home + "/.config/gct"
    }

    public static func path() -> String {
        dir() + "/config.toml"
    }

    /// Every table with a `ticket` or an `ssh` key, sorted by name. A table
    /// with only the old `host`/`port` is skipped: plain TCP links are gone.
    public static func hosts(in tables: [String: [String: String]]) -> [PeerHost] {
        var out = [PeerHost]()
        for (section, vals) in tables where section.hasPrefix(hostPrefix) {
            let name = String(section.dropFirst(hostPrefix.count))
                .trimmingCharacters(in: .whitespaces)
            let ticket = vals["ticket"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let ssh = vals["ssh"]?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !name.isEmpty, !ticket.isEmpty || !ssh.isEmpty else { continue }

            out.append(PeerHost(name: name, ticket: ticket, token: vals["token"] ?? "", ssh: ssh,
                                forward: vals["forward"].flatMap(PortForwarding.init(rawValue:)) ?? .click))
        }
        return out.sorted { $0.name < $1.name }
    }

    /// Names of tables still written for plain TCP (`host`, no `ticket` or
    /// `ssh`): skipped, so whoever reads the config can say so.
    public static func legacyHosts(in tables: [String: [String: String]]) -> [String] {
        tables.filter { section, vals in
            section.hasPrefix(hostPrefix) && vals["host"] != nil && vals["ticket"] == nil && vals["ssh"] == nil
        }.map { String($0.key.dropFirst(hostPrefix.count)) }.sorted()
    }

    /// `[relay.<name>]` tables (url, pin, port) as gctnet spec lines: relays
    /// to use before any ticket names one.
    public static func relays(in tables: [String: [String: String]]) -> [String] {
        tables.filter { $0.key.hasPrefix(relayPrefix) }.sorted { $0.key < $1.key }.compactMap { _, vals in
            guard let url = vals["url"], let pin = vals["pin"] else { return nil }
            return "\(url) \(pin) \(vals["port"] ?? "0")"
        }
    }

    public static func loadRelays() -> [String] {
        guard let text = try? String(contentsOfFile: path(), encoding: .utf8) else {
            return []
        }
        return relays(in: TOML.parse(text))
    }

    /// One `[name]` table of config.toml, raw; empty when absent.
    public static func table(_ name: String) -> [String: String] {
        guard let text = try? String(contentsOfFile: path(), encoding: .utf8) else {
            return [:]
        }
        return TOML.parse(text)[name] ?? [:]
    }

    /// How long an ended keep-open pane lingers before gctd closes it.
    /// `keep-open-ttl` in config.toml ("7d", "12h", "0" = until closed).
    public static let defaultKeepOpenTTL: TimeInterval = 7 * 24 * 3600

    public static func keepOpenTTL() -> TimeInterval {
        guard let text = try? String(contentsOfFile: path(), encoding: .utf8),
              let raw = TOML.parse(text)[""]?["keep-open-ttl"],
              let ttl = Span.parse(raw) else {
            return defaultKeepOpenTTL
        }
        return ttl
    }

    /// Empty when the file is missing or unreadable.
    public static func load() -> [PeerHost] {
        guard let text = try? String(contentsOfFile: path(), encoding: .utf8) else {
            return []
        }
        return hosts(in: TOML.parse(text))
    }

    public static func loadLegacyHosts() -> [String] {
        guard let text = try? String(contentsOfFile: path(), encoding: .utf8) else {
            return []
        }
        return legacyHosts(in: TOML.parse(text))
    }

    /// A label safe for `[host.<name>]`: anything outside letters, digits and `._-` becomes `-`.
    public static func sanitizedName(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespaces).unicodeScalars.map {
            nameChars.contains($0) ? Character($0) : "-"
        }

        return String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// Appends a `[host.<name>]` table. Only ever adds to the file: whatever
    /// else is in it (comments, other tables) stays byte for byte.
    public static func append(_ h: PeerHost, color: String = "", to file: String = PeerConfig.path()) throws {
        guard !h.name.isEmpty, h.name == sanitizedName(h.name) else { throw WriteError.badName }

        var block = "\n[\(hostPrefix)\(h.name)]\n"
        if !h.ticket.isEmpty { block += "ticket = \(quoted(h.ticket))\n" }
        if !h.ssh.isEmpty { block += "ssh = \(quoted(h.ssh))\n" }
        if !h.token.isEmpty { block += "token = \(quoted(h.token))\n" }
        if !color.isEmpty { block += "color = \(quoted(color))\n" }

        guard FileManager.default.fileExists(atPath: file) else {
            try Data(block.utf8).write(to: URL(fileURLWithPath: file))
            return
        }

        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
        defer { try? handle.close() }

        try handle.seekToEnd()
        try handle.write(contentsOf: Data(block.utf8))
    }

    private static func quoted(_ s: String) -> String {
        var out = "\""
        for c in s {
            switch c {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(c)
            }
        }

        return out + "\""
    }
}
