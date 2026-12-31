// The CLI's network verbs: `gctd ticket`, `gctd token`, `gctd tunnel`, and
// `gctd bridge`, which is what an ssh link runs on the far side.

import Foundation
import Common

private let staleNet = "daemon predates gctnet (proto < \(NetProtoVersion)); relaunch the app to refresh it"
private let bridgeBufferBytes = 64 << 10
private let tunnelUsage = "tunnel <host> <port>   (host: a [host.<name>], a ticket, or an ssh destination)"

// Ask the local daemon about its network side. Never over --remote: the
// token is a local secret, so it is read and changed only on that machine.
func netInfo(_ q: NetQuery) -> NetInfo {
    guard cliRemote == nil else { die("ticket and token are local: run them on that machine", .usage) }

    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard w.version >= NetProtoVersion else { die(staleNet) }

    _ = c.conn.send(tag: .netQuery, json: q)
    while let f = c.nextReply() {
        if f.tag == .netInfo, let info: NetInfo = f.decode() {
            return info
        }
        if f.tag == .errorReply {
            let e: ErrorReply? = f.decode()
            die(e?.message ?? "refused")
        }
    }
    die("no reply from daemon")
}

// localhost:<printed> here ─► localhost:<port> on that machine, until ^C.
func runTunnel(_ rest: [String]) -> Never {
    guard rest.count == 2, let port = UInt16(rest[1]), port > 0 else { bad(tunnelUsage) }

    let host = remoteHost(rest[0])
    var net: NetNode?
    let tunnels = Tunnels(net: { net })
    do {
        if case .ticket = host.address {
            net = try NetNode.dialer(relays: PeerConfig.loadRelays())
        }
        let local = try tunnels.port(to: host, remotePort: port, local: port)
        print("localhost:\(local)")
        fflush(stdout)
    } catch {
        die("\(host.address?.shown ?? rest[0]): \(error)", .unreachable)
    }

    // The tunnel lives as long as this process does: ^C ends both.
    withExtendedLifetime(tunnels) {
        dispatchMain()
    }
}

// stdin/stdout ⇄ this daemon's unix socket. ssh already decided who you
// are, and the daemon trusts its own socket, so there is nothing to check.
func runBridge() -> Never {
    signal(SIGPIPE, SIG_IGN)
    let fd = connectUnixSocket(sockPath)
    guard fd >= 0 else { die("daemon not running (\(sockPath))", .unreachable) }

    // Either side ending ends the bridge: ssh gone, or the daemon hung up.
    let done = DispatchSemaphore(value: 0)
    Thread {
        pump(from: STDIN_FILENO, to: fd)
        _ = shutdown(fd, Int32(SHUT_WR))
    }.start()
    Thread {
        pump(from: fd, to: STDOUT_FILENO)
        done.signal()
    }.start()

    done.wait()
    exit(0)
}

private func pump(from src: Int32, to dst: Int32) {
    var buf = [UInt8](repeating: 0, count: bridgeBufferBytes)
    while true {
        let n = read(src, &buf, buf.count)
        if n < 0, errno == EINTR {
            continue
        }
        if n <= 0 {
            return
        }
        guard writeAll(dst, buf, n) else { return }
    }
}

private func writeAll(_ fd: Int32, _ buf: [UInt8], _ count: Int) -> Bool {
    var off = 0
    while off < count {
        let w = buf.withUnsafeBytes { write(fd, $0.baseAddress! + off, count - off) }
        if w < 0, errno == EINTR {
            continue
        }
        if w <= 0 {
            return false
        }
        off += w
    }
    return true
}
