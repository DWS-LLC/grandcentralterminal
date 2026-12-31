import XCTest
@testable import Common

final class TunnelPortTests: XCTestCase {
    private func listen(_ family: Int32) throws -> (fd: Int32, port: UInt16) {
        let fd = socket(family, SOCK_STREAM, 0)
        var port: UInt16 = 0
        if family == AF_INET6 {
            var a = sockaddr_in6()
            a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_addr = in6addr_loopback
            port = try bound(fd, &a) { UInt16(bigEndian: $0.sin6_port) }
        } else {
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
            port = try bound(fd, &a) { UInt16(bigEndian: $0.sin_port) }
        }
        return (fd, port)
    }

    private func bound<A>(_ fd: Int32, _ addr: inout A, _ port: (A) -> UInt16) throws -> UInt16 {
        var len = socklen_t(MemoryLayout<A>.size)
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, len) == 0 && Darwin.listen(fd, 4) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        try XCTSkipUnless(ok, "no loopback for this family")
        return port(addr)
    }

    // Vite listens on ::1 alone. "localhost:5173" would reach it, not a tunnel
    // on 127.0.0.1, so that port isn't free.
    func testAPortTakenOnEitherLoopbackIsTaken() throws {
        for family in [AF_INET, AF_INET6] {
            let server = try listen(family)
            XCTAssertFalse(loopbackFree(server.port))
            close(server.fd)
            XCTAssertTrue(loopbackFree(server.port))
        }
    }

    func testForwardIsClickUnlessAsked() {
        let hosts = PeerConfig.hosts(in: ["host.a": ["ssh": "a", "forward": "auto"], "host.b": ["ssh": "b"],
                                          "host.c": ["ssh": "c", "forward": "sometimes"]])
        XCTAssertEqual(hosts.map(\.forward), [.auto, .click, .click])
        XCTAssertEqual(hosts[0].wants, [.links, .ports])
        XCTAssertEqual(hosts[1].wants, [.links])
    }

    // Older builds send no `wants`; newer ones may send some we don't know.
    func testHelloWants() throws {
        let old = try JSONDecoder().decode(Hello.self, from: Data(#"{"version":13}"#.utf8))
        XCTAssertEqual(old.wants, [])
        let new = try JSONDecoder().decode(Hello.self, from: Data(#"{"version":99,"wants":["links","smells"]}"#.utf8))
        XCTAssertEqual(new.wants.compactMap(ClientWant.init(rawValue:)), [.links])
    }
}
