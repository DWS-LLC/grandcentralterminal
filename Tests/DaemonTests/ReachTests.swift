import XCTest
import Common
@testable import gctd

final class ReachTests: XCTestCase {
    private var dir = ""

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: dir)
    }

    private func get(_ path: String, _ offset: UInt64?) -> FileReply {
        PaneFiles.serve(PaneFile(id: PaneID(), reqID: "r", op: .get, path: path, offset: offset), cwd: dir)
    }

    func testChunksAddUpToTheFile() throws {
        let body = Data((0..<(PaneFileChunkBytes + 10)).map { UInt8(truncatingIfNeeded: $0) })
        try body.write(to: URL(fileURLWithPath: dir + "/a.bin"))

        let first = get("a.bin:3", 0)
        let last = get("a.bin", UInt64(PaneFileChunkBytes))
        XCTAssertEqual(first.size, UInt64(body.count))
        XCTAssertEqual(first.stamp, last.stamp)
        XCTAssertEqual(first.data?.count, PaneFileChunkBytes)
        XCTAssertEqual((first.data ?? Data()) + (last.data ?? Data()), body)
    }

    // An older client sends no offset and expects no size.
    func testWithoutAnOffsetTheWholeFileComes() throws {
        try Data("hi".utf8).write(to: URL(fileURLWithPath: dir + "/a"))
        let reply = get("a", nil)
        XCTAssertEqual(reply.data, Data("hi".utf8))
        XCTAssertNil(reply.size)
    }

    // Opening one for reading would hang until somebody writes.
    func testAFifoIsNotAFile() {
        XCTAssertEqual(mkfifo(dir + "/pipe", 0o600), 0)
        XCTAssertNotNil(get("pipe", 0).error)
    }

    func testFindsThePortsOfChildren() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The shell isn't the one listening, its child is: like `npm run dev`.
        p.arguments = ["-c", "/usr/bin/nc -l 127.0.0.1 \(freePort) & trap 'kill $!' TERM; wait"]
        try p.run()
        defer { p.terminate() }

        let deadline = Date().addingTimeInterval(5)
        var found = [UInt16]()
        while !found.contains(freePort), Date() < deadline {
            usleep(50_000)
            found = ListenPorts.scan([p.processIdentifier])[p.processIdentifier] ?? []
        }
        XCTAssertTrue(found.contains(freePort), "\(found)")
        XCTAssertEqual(ListenPorts.scan([1])[1]?.contains(freePort), true, "init is everyone's parent")
    }
    private let freePort: UInt16 = 47_913
}
