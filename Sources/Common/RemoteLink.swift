// How this machine reaches another gctd: a [host.<name>], a typed address,
// the CLI's --remote. Two ways in, one result: a connected fd for a Conn.
//
//   ticket "gct1…" ─► NetNode.dial ─► iroh: PQ QUIC, hole punching, relays
//   ssh "user@box" ─► ssh user@box gctd bridge ─► that daemon's unix socket

import Foundation

public enum RemoteAddress: Equatable, Sendable {
    case ticket(String)
    case ssh(String)

    private static let sshPrefix = "ssh "
    private static let shownTicketHead = 10
    private static let shownTicketTail = 6

    /// A ticket, or an ssh destination ("ssh user@box", or just "user@box").
    public static func parse(_ input: String) -> RemoteAddress? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains(where: \.isNewline) else { return nil }

        if NetNode.isTicket(s) {
            return .ticket(s)
        }
        let dest = s.hasPrefix(sshPrefix) ? String(s.dropFirst(sshPrefix.count)).trimmingCharacters(in: .whitespaces) : s
        return dest.isEmpty ? nil : .ssh(dest)
    }

    /// What goes back in an address box: parse reads it again.
    public var text: String {
        switch self {
        case .ticket(let t): return t
        case .ssh(let dest): return Self.sshPrefix + dest
        }
    }

    /// For lists and logs: "gct1abcdef…4f2a1c", "ssh user@box".
    public var shown: String {
        switch self {
        case .ticket(let t):
            guard t.count > Self.shownTicketHead + Self.shownTicketTail else { return t }
            return "\(t.prefix(Self.shownTicketHead))…\(t.suffix(Self.shownTicketTail))"
        case .ssh(let dest):
            return Self.sshPrefix + dest
        }
    }

    /// Which daemon: a ticket's endpoint id (its addresses come and go), or
    /// the ssh destination.
    public var key: String {
        switch self {
        case .ticket(let t): return NetNode.ticketID(t) ?? t
        case .ssh(let dest): return "ssh:" + dest.lowercased()
        }
    }
}

public enum RemoteLink {
    /// Connected fd to the daemon `host` names, or a reason it isn't.
    /// Blocks for as long as reaching it takes.
    public static func connect(_ host: PeerHost, net: NetNode?) throws -> Int32 {
        switch host.address {
        case .ticket(let ticket):
            guard let net else { throw NetError(description: "no network node") }
            return try net.dial(ticket: ticket, token: host.token)
        case .ssh(let dest):
            let fd = connectSSHBridge(dest)
            guard fd >= 0 else { throw NetError(description: "ssh \(dest): couldn't start ssh") }
            return fd
        case nil:
            throw NetError(description: "\(host.name): needs ticket = or ssh =")
        }
    }
}
