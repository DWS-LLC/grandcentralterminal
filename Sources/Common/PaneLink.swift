// What a ⌘-click in a pane points at, and where that thing lives.
//
//   "https://x.dev"            ─► url: opened as is
//   "http://localhost:3000"    ─► url, loopback: on a remote pane it needs a tunnel
//   "src/a.swift:12:3"         ─► path: resolved from the pane's cwd, on its machine
//   "file://box/home/me/a.txt" ─► path

import Foundation

public enum PaneLink: Equatable {
    case url(URL)
    case path(String)

    private static let fileScheme = "file"
    private static let authorityMark = "://"
    // Schemes with no "//" after them. Anything else that only looks like a
    // scheme is a path: "main.swift:12" parses as scheme "main.swift".
    private static let bareSchemes: Set<String> = ["mailto", "tel", "magnet", "news", "ssh"]
    private static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]", "0.0.0.0"]
    // The ones a tunnel's 127.0.0.1 listener answers under their own name.
    private static let v4Loopback: Set<String> = ["localhost", "127.0.0.1"]
    private static let webPorts: [String: UInt16] = ["http": 80, "https": 443]
    private static let tunnelHost = "localhost"

    public static func parse(_ text: String) -> PaneLink {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return .path(text) }

        if scheme == fileScheme {
            return .path(url.path)
        }
        let schemed = text.dropFirst(scheme.count).hasPrefix(authorityMark) || bareSchemes.contains(scheme)
        return schemed ? .url(url) : .path(text)
    }

    /// The port a web URL names on its own machine: 3000 for
    /// http://localhost:3000/x, nil for anything that isn't loopback http(s).
    public static func loopbackPort(_ url: URL) -> UInt16? {
        guard let scheme = url.scheme?.lowercased(), let standard = webPorts[scheme],
              let host = url.host?.lowercased(), loopbackHosts.contains(host) else { return nil }

        return url.port.flatMap { UInt16(exactly: $0) } ?? standard
    }

    /// The localhost port a sign-in page will send the browser back to:
    /// 8085 for https://idp.dev/auth?redirect_uri=http%3A%2F%2Flocalhost%3A8085%2Fcb.
    /// The program waiting there is on the pane's machine.
    public static func callbackPort(_ url: URL) -> UInt16? {
        guard isWeb(url), loopbackPort(url) == nil,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }

        return items.lazy.compactMap(\.value).compactMap(URL.init(string:)).compactMap(loopbackPort).first
    }

    /// http or https: all a program may open by itself.
    public static func isWeb(_ url: URL) -> Bool {
        url.scheme.map { webPorts[$0.lowercased()] != nil } ?? false
    }

    /// The same URL through a tunnel's local end. A tunnel on the same port
    /// leaves the host alone too: cookies and CORS tell 127.0.0.1 from localhost.
    public static func tunneled(_ url: URL, localPort: UInt16) -> URL? {
        if loopbackPort(url) == localPort, let host = url.host?.lowercased(), v4Loopback.contains(host) {
            return url
        }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }

        parts.host = tunnelHost
        parts.port = Int(localPort)
        return parts.url
    }
}

public enum PanePath {
    // "a.swift:12", "a.swift:12:3", "a.swift:12:": compilers and grep say where.
    private static let position = try! NSRegularExpression(pattern: #":\d+(:\d+)?:?$"#)

    /// The file a pane's text names, seen from its cwd: "src/a.swift:12:3" in
    /// /repo is /repo/src/a.swift. Nil when nothing is there.
    public static func resolve(_ raw: String, cwd: String, home: String,
                               exists: (String) -> Bool) -> String? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }

        return spellings(text).lazy.map { absolute($0, cwd: cwd, home: home) }.first(where: exists)
    }

    /// The names a printed path may mean, best first: as is, then without
    /// its ":12:3".
    public static func spellings(_ text: String) -> [String] {
        let range = NSRange(text.startIndex..., in: text)
        let bare = position.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        return bare == text || bare.isEmpty ? [text] : [text, bare]
    }

    private static func absolute(_ path: String, cwd: String, home: String) -> String {
        var p = path
        if p == "~" {
            p = home
        } else if p.hasPrefix("~/") {
            p = home + p.dropFirst(1)
        } else if !p.hasPrefix("/") {
            p = cwd + "/" + p
        }
        return (p as NSString).standardizingPath
    }
}

public enum ShellWord {
    private static let plain = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")

    /// One shell argument: left alone when harmless, else single-quoted.
    public static func quote(_ s: String) -> String {
        guard s.isEmpty || !s.unicodeScalars.allSatisfy(plain.contains) else { return s }

        return "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}
