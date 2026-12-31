// localhost here ─► localhost on another machine, so a dev server there opens
// in a browser here.
//
//   browser ─► localhost:3000 ─┬─ ticket: gctnet stream ─► that gctd ─► localhost:3000
//                              └─ ssh:    ssh -L        ─► sshd      ─► localhost:3000
//
// The local port is the remote one when it's free: OAuth callbacks, CORS and
// cookies all care about the number.
//
// One tunnel per (machine, port, wanted local port). A tunnel opened for a
// pane closes with the last pane holding it, so it doesn't sit on :3000 after
// the work is done; one opened for nobody lasts as long as the process.

import Foundation

public final class Tunnels: @unchecked Sendable {
    private enum End {
        case net(UInt16)
        case ssh(SSHForward)

        var port: UInt16 {
            switch self {
            case .net(let port): return port
            case .ssh(let forward): return forward.port
            }
        }

        var alive: Bool {
            switch self {
            case .net: return true
            case .ssh(let forward): return forward.alive
            }
        }
    }

    private struct Key: Hashable {
        let machine: String
        let remotePort: UInt16
        let wanted: UInt16?
    }

    private struct Tunnel {
        let end: End
        var holders: Set<PaneID>
        var pinned: Bool  // opened for nobody in particular: never released
    }

    private let net: () -> NetNode?
    private let lock = NSCondition()  // guards open + opening
    private var open = [Key: Tunnel]()
    private var opening = Set<Key>()

    public init(net: @escaping () -> NetNode?) {
        self.net = net
    }

    /// The local port that reaches `remotePort` on `host`'s machine: `local`
    /// if nothing here has it, else any. Blocks while the tunnel comes up; an
    /// open one is reused.
    public func port(to host: PeerHost, remotePort: UInt16, local: UInt16? = nil,
                     holder: PaneID? = nil) throws -> UInt16 {
        guard let address = host.address else {
            throw NetError(description: "\(host.name): needs ticket = or ssh =")
        }
        let key = Key(machine: address.key, remotePort: remotePort, wanted: local)

        lock.lock(); defer { lock.unlock() }
        // Someone is already opening this one: take theirs. Other machines
        // don't wait, so one dead host can't hold up the rest.
        while opening.contains(key) {
            lock.wait()
        }
        if var live = open[key], live.end.alive {
            if let holder { live.holders.insert(holder) } else { live.pinned = true }
            open[key] = live
            return live.end.port
        }

        opening.insert(key)
        lock.unlock()
        let made = Result { try dial(address, token: host.token, remotePort: remotePort, local: local) }
        lock.lock()
        opening.remove(key)
        lock.broadcast()

        let end = try made.get()
        // One that died (its ssh dropped) still has the panes that held it.
        let before = open[key]
        open[key] = Tunnel(end: end, holders: (before?.holders ?? []).union(holder.map { [$0] } ?? []),
                           pinned: holder == nil || before?.pinned == true)
        return end.port
    }

    /// The pane is gone (`ports` nil), or stopped listening on `ports`.
    public func release(_ holder: PaneID, ports: Set<UInt16>? = nil) {
        lock.lock(); defer { lock.unlock() }
        for (key, var tunnel) in open where tunnel.holders.contains(holder) {
            guard ports?.contains(key.remotePort) ?? true else { continue }

            tunnel.holders.remove(holder)
            open[key] = tunnel
            guard tunnel.holders.isEmpty, !tunnel.pinned else { continue }

            // Dropping an SSHForward ends its ssh.
            open.removeValue(forKey: key)
            if case .net(let port) = tunnel.end { net()?.unforward(port) }
        }
    }

    private func dial(_ address: RemoteAddress, token: String, remotePort: UInt16, local: UInt16?) throws -> End {
        let want = local.flatMap { loopbackFree($0) ? $0 : nil } ?? 0

        switch address {
        case .ticket(let ticket):
            guard let net = net() else { throw NetError(description: "no network node") }
            return .net(try net.forward(ticket: ticket, token: token, remotePort: remotePort, localPort: want))
        case .ssh(let dest):
            guard let forward = SSHForward(dest, remotePort: remotePort, localPort: want) else {
                throw NetError(description: "ssh \(dest): couldn't forward port \(remotePort) (key or agent auth only)")
            }
            return .ssh(forward)
        }
    }
}
