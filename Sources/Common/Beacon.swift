// LAN discovery: a daemon on the network shouts "gct2 <ticket> <name>" over UDP
// broadcast, and a canvas listening on the same port learns who is out there.
//
//   gctd --port=7420 ─ UDP broadcast :7421, every 3s ─► BeaconListener ─► [DiscoveredHost]
//                      (one per subnet it sits on)       (forgets a host after 10s of silence)
//
// A beacon carries the ticket, never a token: finding a host doesn't get you in.

import Foundation

#if os(Linux) && canImport(Musl)
import Musl
#endif

public let GCTBeaconPort: UInt16 = 7421

private let beaconMagic = "gct2"
private let beaconIntervalSecs: TimeInterval = 3
private let beaconTTLSecs: TimeInterval = 10
// One unfragmented datagram: room for a ticket with a few relays.
private let beaconMaxBytes = 1400
private let listenPollSecs = 1
// <net/if.h> flag bits, the same on Linux and the BSDs; the imported names
// differ by libc (enum, Int, Int32), so the numbers are spelled out.
private let ifUp: UInt32 = 0x1
private let ifBroadcast: UInt32 = 0x2
private let ifLoopback: UInt32 = 0x8
// 255.255.255.255 and 0.0.0.0 in network order (both read the same either way up).
private let limitedBroadcast: UInt32 = 0xFFFF_FFFF
private let anyAddress: UInt32 = 0

#if os(Linux)
#if canImport(Musl)
private let sockDgram: Int32 = SOCK_DGRAM
#else
private let sockDgram: Int32 = Int32(SOCK_DGRAM.rawValue)
#endif
#else
private let sockDgram: Int32 = SOCK_DGRAM
#endif

public struct DiscoveredHost: Equatable, Sendable {
    public let name: String
    public let address: String  // where the beacon came from, for showing
    public let ticket: String

    public init(name: String, address: String, ticket: String) {
        self.name = name
        self.address = address
        self.ticket = ticket
    }
}

public enum BeaconWire {
    public static func encode(ticket: String, name: String) -> Data {
        Data("\(beaconMagic) \(ticket) \(name)".utf8.prefix(beaconMaxBytes))
    }

    /// Nil for anything that isn't a beacon: other traffic on the port is ignored.
    public static func decode(_ data: Data) -> (ticket: String, name: String)? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }

        let parts = text.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3, parts[0] == beaconMagic, NetNode.isTicket(String(parts[1])) else { return nil }

        return (String(parts[1]), String(parts[2]))
    }
}

private func inetAddress(_ ip: UInt32, port: UInt16) -> sockaddr_in {
    var addr = sockaddr_in()
#if canImport(Darwin)
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
#endif
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = ip
    return addr
}

public final class BeaconSender: @unchecked Sendable {
    // Asked each round: a ticket's addresses fill in as the node learns them.
    private let ticket: () -> String
    private let name: String

    public init(ticket: @escaping () -> String, name: String = BeaconSender.hostLabel()) {
        self.ticket = ticket
        self.name = name
    }

    /// "mac-studio.local" announces as "mac-studio".
    public static func hostLabel() -> String {
        let full = ProcessInfo.processInfo.hostName
        return full.split(separator: ".").first.map(String.init) ?? full
    }

    public func start() {
        Thread { [self] in announce() }.start()
    }

    private func announce() {
        let fd = socket(AF_INET, sockDgram, 0)
        guard fd >= 0 else { return }

        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))

        while true {
            let payload = BeaconWire.encode(ticket: ticket(), name: name)
            for target in Self.broadcastTargets() {
                var addr = inetAddress(target, port: GCTBeaconPort)
                _ = payload.withUnsafeBytes { raw in
                    withUnsafePointer(to: &addr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, raw.baseAddress, raw.count, 0, $0,
                                   socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
            Thread.sleep(forTimeInterval: beaconIntervalSecs)
        }
    }

    // Each up, non-loopback IPv4 interface's own broadcast address
    // (addr | ~mask), in network order: the limited broadcast alone only
    // leaves by the default route. Falls back to it when nothing qualifies.
    private static func broadcastTargets() -> [UInt32] {
        var found = [UInt32]()
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [limitedBroadcast] }
        defer { freeifaddrs(list) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next

            let flags = UInt32(truncatingIfNeeded: entry.ifa_flags)
            guard flags & ifUp != 0, flags & ifBroadcast != 0, flags & ifLoopback == 0,
                  let addr = entry.ifa_addr, let mask = entry.ifa_netmask,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }

            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let net = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            found.append(ip | ~net)
        }

        return found.isEmpty ? [limitedBroadcast] : found
    }
}

public final class BeaconListener: @unchecked Sendable {
    /// The whole current list, whenever it changes. Called off the main thread.
    public var onChange: (([DiscoveredHost]) -> Void)?

    private struct Sighting {
        let host: DiscoveredHost
        var seen: Date
    }

    private let lock = NSLock()
    // Bumped by start and stop; a listener thread runs only while its number is current.
    private var generation = 0
    private var sightings = [String: Sighting]()

    public init() {}

    public func start() {
        lock.lock()
        generation += 1
        let mine = generation
        sightings = [:]
        lock.unlock()

        Thread { [self] in listen(generation: mine) }.start()
    }

    public func stop() {
        lock.lock()
        generation += 1
        lock.unlock()
    }

    private func isCurrent(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation
    }

    private func listen(generation gen: Int) {
        let fd = socket(AF_INET, sockDgram, 0)
        guard fd >= 0 else { return }
        defer { _ = closeSocket(fd) }

        // Several canvases (or a stop/start in a hurry) share the port.
        var on: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, size)
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, size)

        // A timeout wakes the loop to expire hosts and notice stop().
        var tv = timeval(tv_sec: listenPollSecs, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var local = inetAddress(anyAddress, port: GCTBeaconPort)
        let bound = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return }

        var buffer = [UInt8](repeating: 0, count: beaconMaxBytes)
        while isCurrent(gen) {
            var changed = expire()
            if let host = receive(fd, into: &buffer), remember(host) {
                changed = true
            }
            if changed, isCurrent(gen) {
                onChange?(current())
            }
        }
    }

    // One datagram's host, or nil on timeout and on anything that isn't a beacon.
    private func receive(_ fd: Int32, into buffer: inout [UInt8]) -> DiscoveredHost? {
        var from = sockaddr_in()
        var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &from) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
                recvfrom(fd, &buffer, buffer.count, 0, addr, &fromLen)
            }
        }
        guard got > 0, let beacon = BeaconWire.decode(Data(buffer.prefix(got))) else { return nil }

        var ip = from.sin_addr
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &ip, &text, socklen_t(text.count)) != nil else { return nil }

        return DiscoveredHost(name: beacon.name, address: String(cString: text), ticket: beacon.ticket)
    }

    // True when the list changed: a new host, or one whose name moved.
    private func remember(_ host: DiscoveredHost) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let key = RemoteAddress.ticket(host.ticket).key
        let changed = sightings[key]?.host != host
        sightings[key] = Sighting(host: host, seen: Date())
        return changed
    }

    // True when somebody went quiet.
    private func expire() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let cutoff = Date().addingTimeInterval(-beaconTTLSecs)
        let before = sightings.count
        sightings = sightings.filter { $0.value.seen >= cutoff }
        return sightings.count != before
    }

    private func current() -> [DiscoveredHost] {
        lock.lock()
        defer { lock.unlock() }

        return sightings.values.map(\.host).sorted { ($0.name, $0.address) < ($1.name, $1.address) }
    }
}
