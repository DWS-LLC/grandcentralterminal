// Reach a remote gctd over ssh: run `gctd bridge` there, which pipes its
// stdio to that daemon's unix socket.
//
//   here <--socketpair--> ssh <dest> gctd bridge ---> daemon.sock (there)
//
// ssh's stdin/stdout are one end of a socketpair, so the result is a plain
// socket fd and the framed Conn doesn't know the difference. Closing the
// fd makes ssh see EOF and exit; ssh dying gives the reader an EOF. No port
// is open on the remote: ssh's auth is the door, and the daemon trusts its
// own unix socket. Key exchange is whatever your OpenSSH negotiates (10.0+
// prefers mlkem768x25519-sha256, post-quantum).

import Foundation

private let sshPath = "/usr/bin/ssh"
private let sshConnectTimeoutSecs = 5
// Non-interactive ssh shells rarely have ~/.local/bin on PATH; gctd lives there.
private let bridgeCommand = #"PATH="$HOME/.local/bin:$PATH" exec gctd bridge"#

/// Connected fd bridged through ssh to `dest` ("user@box", an ~/.ssh/config
/// alias, or "-J bastion box"), or -1 if ssh couldn't launch. Auth failures
/// surface later as EOF (BatchMode: never prompts).
public func connectSSHBridge(_ dest: String) -> Int32 {
    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, sockStream, 0, &pair) == 0 else { return -1 }

    let child = FileHandle(fileDescriptor: pair[1], closeOnDealloc: false)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: sshPath)
    p.arguments = [
        "-T",
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=\(sshConnectTimeoutSecs)",
        "-o", "ServerAliveInterval=15",
    ] + dest.split(whereSeparator: \.isWhitespace).map(String.init) + ["--", bridgeCommand]
    p.standardInput = child
    p.standardOutput = child
    p.standardError = FileHandle.nullDevice

    do {
        try p.run()
    } catch {
        _ = closeSocket(pair[0])
        _ = closeSocket(pair[1])
        return -1
    }

    // Parent keeps only its end; the child owns the other.
    _ = closeSocket(pair[1])
    return pair[0]
}

private let loopback: UInt32 = 0x7F00_0001  // 127.0.0.1
private let forwardWaitSecs: TimeInterval = 10
private let forwardPollSecs: TimeInterval = 0.1
// Holds the session open for as long as its stdin is: ours, so it ends with us.
private let holdCommand = "cat"

private func loopbackAddress(port: UInt16) -> sockaddr_in {
    var addr = sockaddr_in()
#if canImport(Darwin)
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
#endif
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = loopback.bigEndian
    return addr
}

// A port nothing listens on right now: bind :0, read it back, let go.
private func freeLoopbackPort() -> UInt16? {
    let fd = socket(AF_INET, sockStream, 0)
    guard fd >= 0 else { return nil }
    defer { _ = closeSocket(fd) }

    var addr = loopbackAddress(port: 0)
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            bind(fd, sa, len) == 0 && getsockname(fd, sa, &len) == 0
        }
    }
    return bound ? UInt16(bigEndian: addr.sin_port) : nil
}

/// Whether `localhost:<port>` is ours to take. Asks ::1 too: a dev server on
/// [::1]:3000 alone would still win the browser's "localhost:3000" over a
/// tunnel on 127.0.0.1:3000.
func loopbackFree(_ port: UInt16) -> Bool {
    guard !loopbackAnswers(port), !loopback6Answers(port) else { return false }

    let fd = socket(AF_INET, sockStream, 0)
    guard fd >= 0 else { return false }
    defer { _ = closeSocket(fd) }

    var addr = loopbackAddress(port: port)
    return withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}

private func loopback6Answers(_ port: UInt16) -> Bool {
    let fd = socket(AF_INET6, sockStream, 0)
    guard fd >= 0 else { return false }
    defer { _ = closeSocket(fd) }

    var addr = sockaddr_in6()
#if canImport(Darwin)
    addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
#endif
    addr.sin6_family = sa_family_t(AF_INET6)
    addr.sin6_port = port.bigEndian
    addr.sin6_addr = in6addr_loopback
    return withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
        }
    }
}

private func loopbackAnswers(_ port: UInt16) -> Bool {
    let fd = socket(AF_INET, sockStream, 0)
    guard fd >= 0 else { return false }
    defer { _ = closeSocket(fd) }

    var addr = loopbackAddress(port: port)
    return withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}

/// `ssh -L`: localhost:port here reaches localhost:remotePort on `dest`.
///
///   us ──stdin pipe──► ssh -L port:127.0.0.1:remotePort dest cat
///
/// The remote `cat` reads our pipe, so the tunnel dies when this process does.
public final class SSHForward {
    public let port: UInt16
    private let process = Process()
    private let hold = Pipe()

    public var alive: Bool { process.isRunning }

    /// Nil when ssh can't start or the forward isn't up within 10s.
    /// `localPort`: the one to listen on; 0 = any free one.
    public init?(_ dest: String, remotePort: UInt16, localPort: UInt16 = 0) {
        guard let local = localPort == 0 ? freeLoopbackPort() : localPort else { return nil }
        port = local

        process.executableURL = URL(fileURLWithPath: sshPath)
        process.arguments = [
            "-T",
            "-o", "BatchMode=yes",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ConnectTimeout=\(sshConnectTimeoutSecs)",
            "-o", "ServerAliveInterval=15",
            "-o", "RemoteCommand=none",
            "-L", "127.0.0.1:\(local):127.0.0.1:\(remotePort)",
        ] + dest.split(whereSeparator: \.isWhitespace).map(String.init) + ["--", holdCommand]
        process.standardInput = hold
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }

        // ssh listens only once it has logged in.
        let deadline = Date().addingTimeInterval(forwardWaitSecs)
        while process.isRunning, Date() < deadline {
            if loopbackAnswers(local) {
                return
            }
            Thread.sleep(forTimeInterval: forwardPollSecs)
        }
        process.terminate()
        return nil
    }

    deinit {
        process.terminate()
    }
}
