import XCTest
@testable import Common

final class DiscoveryTests: XCTestCase {
    // A real ticket: only a node can mint one.
    private func ticket() throws -> String {
        try NetNode.dialer().ticket
    }

    func testBeaconRoundTrip() throws {
        let mine = try ticket()
        let beacon = BeaconWire.decode(BeaconWire.encode(ticket: mine, name: "mac studio"))
        XCTAssertEqual(beacon?.ticket, mine)
        XCTAssertEqual(beacon?.name, "mac studio")
    }

    func testStrangersAreIgnored() {
        XCTAssertNil(BeaconWire.decode(Data("hello".utf8)))
        XCTAssertNil(BeaconWire.decode(Data("gct1 7420 box".utf8)))
        XCTAssertNil(BeaconWire.decode(Data("gct2 notaticket box".utf8)))
        XCTAssertNil(BeaconWire.decode(Data("gct2 gct1aaaa box".utf8)))
    }

    func testAddresses() throws {
        let mine = try ticket()
        XCTAssertEqual(RemoteAddress.parse(" \(mine)\n"), .ticket(mine))
        XCTAssertEqual(RemoteAddress.parse("me@box"), .ssh("me@box"))
        XCTAssertEqual(RemoteAddress.parse("ssh -J bastion box"), .ssh("-J bastion box"))
        XCTAssertEqual(RemoteAddress.parse(RemoteAddress.ssh("me@box").text), .ssh("me@box"))
        XCTAssertNil(RemoteAddress.parse(""))
        XCTAssertNil(RemoteAddress.parse("a\nb"))
    }

    // Addresses come and go; the daemon a ticket names doesn't.
    func testTicketKeyIsTheDaemon() throws {
        let node = try NetNode.dialer()
        let key = RemoteAddress.ticket(node.ticket).key
        XCTAssertEqual(key, NetNode.ticketID(node.ticket))
        XCTAssertNotEqual(key, RemoteAddress.ticket(try ticket()).key)
        XCTAssertNil(NetNode.ticketID("me@box"))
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

        let host = PeerHost(name: "box", token: "s\"3#cret", ssh: "-J me@bastion box")
        try PeerConfig.append(host, color: "#f59e0b", to: file)

        let text = try String(contentsOfFile: file, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix(before))
        XCTAssertEqual(PeerConfig.hosts(in: TOML.parse(text)), [host])
        XCTAssertEqual(TOML.parse(text)["host.box"]?["color"], "#f59e0b")
    }

    func testAppendRefusesAHeaderBreakingName() {
        let host = PeerHost(name: "a]b", ssh: "me@box")
        XCTAssertThrowsError(try PeerConfig.append(host, to: "/dev/null"))
    }
}
