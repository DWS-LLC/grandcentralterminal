// localhost here ─► localhost on another machine, so a dev server there opens
// in a browser here.
//
//   browser ─► localhost:54321 ─┬─ ticket: gctnet stream ─► that gctd ─► localhost:3000
//                               └─ ssh:    ssh -L        ─► sshd      ─► localhost:3000
//
// One tunnel per (machine, port), kept for the life of the process.

import Foundation

public final class Tunnels: @unchecked Sendable {
    private enum End {
        case net(UInt16)
        case ssh(SSHForward)
    }

    private let net: () -> NetNode?
    private let lock = NSLock()
    private var ends = [String: End]()

    public init(net: @escaping () -> NetNode?) {
        self.net = net
    }

    /// The local port that reaches `remotePort` on `host`'s machine. Blocks
    /// while the tunnel comes up; an open one is reused.
    public func port(to host: PeerHost, remotePort: UInt16) throws -> UInt16 {
        guard let address = host.address else {
            throw NetError(description: "\(host.name): needs ticket = or ssh =")
        }

        let key = "\(address.key)|\(remotePort)"
        lock.lock(); defer { lock.unlock() }
        switch ends[key] {
        case .net(let port):
            return port
        case .ssh(let forward) where forward.alive:
            return forward.port
        default:
            break
        }

        let end = try open(address, token: host.token, remotePort: remotePort)
        ends[key] = end
        switch end {
        case .net(let port): return port
        case .ssh(let forward): return forward.port
        }
    }

    private func open(_ address: RemoteAddress, token: String, remotePort: UInt16) throws -> End {
        switch address {
        case .ticket(let ticket):
            guard let net = net() else { throw NetError(description: "no network node") }
            return .net(try net.forward(ticket: ticket, token: token, remotePort: remotePort))
        case .ssh(let dest):
            guard let forward = SSHForward(dest, remotePort: remotePort) else {
                throw NetError(description: "ssh \(dest): couldn't forward port \(remotePort)")
            }
            return .ssh(forward)
        }
    }
}
