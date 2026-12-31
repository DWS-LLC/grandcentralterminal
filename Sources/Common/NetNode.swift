// The network layer's Swift face. Every link between machines goes through
// here; nothing above this file sees iroh, QUIC or a key.
//
//   Server / PeerLink / CanvasConn / CLI
//          │ fds (a plain Conn rides on each)
//   NetNode  ◄── this file
//          │ C ABI
//   gctnet (net/, Rust): iroh, PQ key exchange, ML-DSA identity, token, relay
//
// Every call blocks its thread; never call one on the main thread.

import CGCTNet
import Foundation

public struct NetError: Error, CustomStringConvertible {
    public let description: String
}

public final class NetNode: @unchecked Sendable {
    public enum Role {
        case serve   // gctd: admits peers, hosts a relay, also dials
        case client  // canvas, CLI: dials only
    }

    public struct Arrival {
        public let fd: Int32
        public let peer: String
    }

    private let handle: OpaquePointer
    private static let noKeyDir = ""

    /// Dial-only, with a throwaway identity: nothing kept on disk. The far
    /// daemon admits by token, not by who calls.
    public static func dialer(relays: [String] = []) throws -> NetNode {
        try NetNode(dir: noKeyDir, role: .client, relays: relays)
    }

    /// `dir` keeps this node's keys. `relays`: spec lines ("<url> <pin> [port]").
    public init(dir: String, role: Role, port: UInt16 = 0, relayPort: UInt16 = 0,
                relayHosts: [String] = [], relays: [String] = []) throws {
        let mode = role == .serve ? Int32(GCTNET_SERVE.rawValue) : Int32(GCTNET_CLIENT.rawValue)
        var err: UnsafeMutablePointer<CChar>?
        let made = gctnet_start(dir, mode, port, relayPort,
                                relayHosts.joined(separator: ","),
                                relays.joined(separator: "\n"), &err)
        guard let made else { throw NetError(description: Self.take(err) ?? "gctnet failed to start") }
        handle = made
    }

    deinit {
        gctnet_stop(handle)
    }

    /// "gct1…": who this node is and where. Not a secret.
    public var ticket: String {
        Self.take(gctnet_ticket(handle)) ?? ""
    }

    /// Spec lines for the relays this node advertises.
    public var relayLines: [String] {
        (Self.take(gctnet_relays(handle)) ?? "").split(separator: "\n").map(String.init)
    }

    public static func isTicket(_ s: String) -> Bool {
        gctnet_ticket_valid(s.trimmingCharacters(in: .whitespacesAndNewlines)) == 1
    }

    /// The daemon a ticket names: same id across its tickets, nil if not one.
    public static func ticketID(_ s: String) -> String? {
        take(gctnet_ticket_id(s.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// Serve: who gets in ("" = anyone). Peers on the old token are dropped.
    public func setToken(_ token: String) {
        gctnet_set_token(handle, token)
    }

    public func addRelays(_ lines: [String]) {
        gctnet_add_relays(handle, lines.joined(separator: "\n"))
    }

    /// Serve: the next admitted peer's session stream. Nil once stopped.
    public func accept() -> Arrival? {
        var peer: UnsafeMutablePointer<CChar>?
        let fd = gctnet_accept(handle, &peer)
        let who = Self.take(peer) ?? ""
        guard fd >= 0 else { return nil }
        return Arrival(fd: fd, peer: who)
    }

    /// A session stream to the daemon `ticket` names; the caller owns the fd.
    public func dial(ticket: String, token: String) throws -> Int32 {
        var err: UnsafeMutablePointer<CChar>?
        let fd = gctnet_dial(handle, ticket, token, &err)
        guard fd >= 0 else { throw NetError(description: Self.take(err) ?? "dial failed") }
        return fd
    }

    /// localhost:<returned> here ─► localhost:<remotePort> on that machine.
    /// `localPort`: the one to listen on; 0 = any free one.
    public func forward(ticket: String, token: String, remotePort: UInt16, localPort: UInt16 = 0) throws -> UInt16 {
        var err: UnsafeMutablePointer<CChar>?
        var local = localPort
        guard gctnet_forward(handle, ticket, token, remotePort, &local, &err) == 0 else {
            throw NetError(description: Self.take(err) ?? "forward failed")
        }
        return local
    }

    public func unforward(_ localPort: UInt16) {
        gctnet_unforward(handle, localPort)
    }

    /// The browser door on TCP `port`; its sessions arrive via accept().
    /// No cert/key = self-signed. Returns the cert's SHA-256 ("AB:CD:…").
    public func openWeb(port: UInt16, cert: String = "", key: String = "") throws -> String {
        var err: UnsafeMutablePointer<CChar>?
        guard let fingerprint = Self.take(gctnet_web(handle, port, cert, key, &err)) else {
            throw NetError(description: Self.take(err) ?? "web door failed")
        }
        return fingerprint
    }

    // Copy a string gctnet handed us, then give it back.
    private static func take(_ s: UnsafeMutablePointer<CChar>?) -> String? {
        guard let s else { return nil }
        defer { gctnet_free(s) }
        return String(cString: s)
    }
}
