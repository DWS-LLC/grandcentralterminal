import XCTest
@testable import Common

final class DiscoveryTests: XCTestCase {
    func testBeaconRoundTrip() {
        let wire = BeaconWire.encode(port: 7420, name: "mac studio")
        let beacon = BeaconWire.decode(wire)
        XCTAssertEqual(beacon?.port, 7420)
        XCTAssertEqual(beacon?.name, "mac studio")
    }

    func testStrangersAreIgnored() {
        XCTAssertNil(BeaconWire.decode(Data("hello".utf8)))
        XCTAssertNil(BeaconWire.decode(Data("gct1 notaport box".utf8)))
        XCTAssertNil(BeaconWire.decode(Data("gct1 0 box".utf8)))
        XCTAssertNil(BeaconWire.decode(Data("gct2 7420 box".utf8)))
    }

    func testAddresses() {
        XCTAssertEqual(HostAddress.parse("box")?.host, "box")
        XCTAssertEqual(HostAddress.parse("box")?.port, GCTDefaultPort)
        XCTAssertEqual(HostAddress.parse(" 10.0.0.5:9000 ")?.port, 9000)
        XCTAssertEqual(HostAddress.parse("[::1]:9000")?.host, "::1")
        XCTAssertEqual(HostAddress.parse("[::1]")?.port, GCTDefaultPort)
        XCTAssertEqual(HostAddress.parse("fe80::1")?.host, "fe80::1")
        XCTAssertNil(HostAddress.parse(""))
        XCTAssertNil(HostAddress.parse("box:"))
        XCTAssertNil(HostAddress.parse(":7420"))
        XCTAssertNil(HostAddress.parse("box:0"))
        XCTAssertNil(HostAddress.parse("a b"))
    }

    func testNamesAreSafeToPutInATableHeader() {
        XCTAssertEqual(PeerConfig.sanitizedName(" my box]\n"), "my-box")
        XCTAssertEqual(PeerConfig.sanitizedName("10.0.0.5"), "10.0.0.5")
        XCTAssertEqual(PeerConfig.sanitizedName("]["), "")
    }

    func testAppendKeepsTheFileAndReadsBack() throws {
        let dir = NSTemporaryDirectory() + "gct-append-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let file = dir + "/config.toml"
        let before = "# mine\nsnapping = true"
        try before.write(toFile: file, atomically: true, encoding: .utf8)

        let host = PeerHost(name: "box", host: "10.0.0.5", port: 9000,
                            token: "s\"3#cret", proxy: "me@bastion")
        try PeerConfig.append(host, color: "#f59e0b", to: file)

        let text = try String(contentsOfFile: file, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix(before))
        XCTAssertEqual(PeerConfig.hosts(in: TOML.parse(text)), [host])
        XCTAssertEqual(TOML.parse(text)["host.box"]?["color"], "#f59e0b")
    }

    func testAppendRefusesAHeaderBreakingName() {
        let host = PeerHost(name: "a]b", host: "10.0.0.5")
        XCTAssertThrowsError(try PeerConfig.append(host, to: "/dev/null"))
    }
}
