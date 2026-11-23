// [host.<name>] tables of config.toml: the machines this one can reach.
// The canvas reads them for its session list and colors, gctd for its peer
// links, so both parse them here.

import Foundation

public struct PeerHost: Equatable, Sendable {
    public var name: String   // [host.<name>] label
    public var host: String   // TCP address (ssh-tunnel endpoint ok)
    public var port: UInt16
    public var token: String
    public var proxy: String  // ssh jump host; "" = direct

    public init(name: String, host: String, port: UInt16 = GCTDefaultPort,
                token: String = "", proxy: String = "") {
        self.name = name; self.host = host; self.port = port
        self.token = token; self.proxy = proxy
    }
}

public enum PeerConfig {
    private static let hostPrefix = "host."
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

    /// Every table with a non-empty `host` key, sorted by name.
    public static func hosts(in tables: [String: [String: String]]) -> [PeerHost] {
        var out = [PeerHost]()
        for (section, vals) in tables where section.hasPrefix(hostPrefix) {
            let name = String(section.dropFirst(hostPrefix.count))
                .trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, let h = vals["host"]?.trimmingCharacters(in: .whitespaces),
                  !h.isEmpty else { continue }

            let port = vals["port"].flatMap(UInt16.init).flatMap { $0 > 0 ? $0 : nil }
            out.append(PeerHost(name: name, host: h, port: port ?? GCTDefaultPort,
                                token: vals["token"] ?? "",
                                proxy: vals["proxy"]?.trimmingCharacters(in: .whitespaces) ?? ""))
        }
        return out.sorted { $0.name < $1.name }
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
        block += "host = \(quoted(h.host))\n"
        block += "port = \(h.port)\n"
        if !h.token.isEmpty { block += "token = \(quoted(h.token))\n" }
        if !h.proxy.isEmpty { block += "proxy = \(quoted(h.proxy))\n" }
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

/// What a person types for a daemon: "host", "host:7421", "[::1]:7421" or a bare IPv6.
public enum HostAddress {
    public static func parse(_ input: String) -> (host: String, port: UInt16)? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains(where: \.isWhitespace) else { return nil }

        if s.hasPrefix("[") {
            return bracketed(s)
        }

        // Two colons or more can only be an IPv6 address with no port.
        let colons = s.filter { $0 == ":" }.count
        guard colons == 1, let colon = s.firstIndex(of: ":") else {
            return (s, GCTDefaultPort)
        }

        let host = String(s[..<colon])
        guard !host.isEmpty, let port = UInt16(s[s.index(after: colon)...]), port > 0 else { return nil }

        return (host, port)
    }

    private static func bracketed(_ s: String) -> (host: String, port: UInt16)? {
        guard let close = s.firstIndex(of: "]") else { return nil }

        let host = String(s[s.index(after: s.startIndex)..<close])
        let rest = s[s.index(after: close)...]
        guard !host.isEmpty else { return nil }

        if rest.isEmpty {
            return (host, GCTDefaultPort)
        }
        guard rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()), port > 0 else { return nil }

        return (host, port)
    }
}
