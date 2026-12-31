// The machine a pane's program is really on, and the two things a client
// needs from it: a port and a file. One hop per daemon; a peer resolves the
// rest on its side.
//
//   here       pty and program on this machine
//   ssh(box)   pty here, but someone typed `ssh box` in it
//   peer(b)    pty on another gctd, which may be in an ssh of its own

import Foundation
import Common

enum PaneMachine {
    case here(cwd: String)
    case ssh(dest: String, cwd: String?, localCwd: String)
    case peer(RemotePane)
}

final class PaneReach: @unchecked Sendable {
    private let tunnels: Tunnels

    init(net: NetNode?) {
        tunnels = Tunnels(net: { net })
    }

    /// `done` runs once, on any thread: a port on this machine's localhost.
    func tunnel(_ machine: PaneMachine, _ req: OpenTunnel, done: @escaping PeerTunnelDone) {
        switch machine {
        case .here:
            done(TunnelReply(reqID: req.reqID, port: req.port))
        case .ssh(let dest, _, _):
            open(PeerHost(name: dest, ssh: dest), req.port, for: req, done)
        case .peer(let proxy):
            // Which port on the peer's localhost? Its own number, unless the
            // pane is in an ssh over there. Any will do: nobody browses there.
            proxy.tunnel(req) { [self] reply in
                guard let port = reply.port, let host = proxy.peerHost else {
                    done(TunnelReply(reqID: req.reqID, error: reply.error ?? PeerError.offline.description))
                    return
                }

                open(host, port, for: req, done)
            }
        }
    }

    private func open(_ host: PeerHost, _ port: UInt16, for req: OpenTunnel, _ done: @escaping PeerTunnelDone) {
        DispatchQueue.global().async { [self] in
            do {
                let local = try tunnels.port(to: host, remotePort: port, local: req.local, holder: req.id)
                done(TunnelReply(reqID: req.reqID, port: local))
            } catch {
                done(TunnelReply(reqID: req.reqID, error: "\(error)"))
            }
        }
    }

    func file(_ machine: PaneMachine, _ req: PaneFile, done: @escaping PeerFileDone) {
        if case .peer(let proxy) = machine {
            proxy.file(req, done: done)
            return
        }

        // Off the read thread: a big file must not hold up this client's keys.
        DispatchQueue.global().async {
            switch machine {
            case .here(let cwd):
                done(PaneFiles.serve(req, cwd: cwd))
            case .ssh(let dest, let cwd, let localCwd):
                done(SSHFiles.serve(req, dest: dest, cwd: cwd, localCwd: localCwd))
            case .peer:
                break
            }
        }
    }

    /// The pane closed, or its program moved machines (`ports` nil), or it
    /// stopped listening on `ports`.
    func release(_ id: PaneID, ports: Set<UInt16>? = nil) {
        tunnels.release(id, ports: ports)
    }
}
