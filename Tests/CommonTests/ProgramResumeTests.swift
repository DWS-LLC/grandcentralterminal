import XCTest
import Foundation
@testable import Common

final class ProgramResumeTests: XCTestCase {
    private let token = "dummy-token-replace-me"
    private let now: Int64 = 1795543200

    // Signs `message` the way a program does: mac over message + ":" + token.
    private func body(_ message: String) -> [UInt8] {
        let mac = SHA256.hex(Array((message + ":" + token).utf8))
        return Array((message + ":mac=" + mac).utf8)
    }

    private func verify(_ message: String, lastTime: Int64? = nil) -> ProgramResume.Verdict {
        ProgramResume.verify(body(message), token: token, now: now) { _ in lastTime }
    }

    func testSHA256Vectors() {
        XCTAssertEqual(SHA256.hex(Array("abc".utf8)),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256.hex([]),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        // 56 bytes: forces the padding into a second block.
        XCTAssertEqual(SHA256.hex(Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    }

    func testSpecExampleClearIsAccepted() {
        // Spec "Valid reports": pid 74877 clears its record.
        let verdict = ProgramResume.verify(
            Array("pid=74877:time=1795543200:clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93".utf8),
            token: token, now: now) { _ in nil }
        XCTAssertEqual(verdict, .accept(.init(pid: 74877, time: now, argv: nil, cwd: nil)))
    }

    func testSpecExampleArgvAndCwdAreDecoded() {
        let verdict = ProgramResume.verify(
            Array("pid=74877:time=1795543200:argv=bGF6eWdpdA==:cwd=L2hvbWUvdXNlci9zcmMvcHJvamVjdA==:mac=35cb909805c380336efd3689a125acc774a9dec8422a1d21492ebec06ca758e1".utf8),
            token: token, now: now) { _ in nil }
        XCTAssertEqual(verdict, .accept(.init(pid: 74877, time: now, argv: ["lazygit"],
                                              cwd: "/home/user/src/project")))
    }

    func testWrongMacIsIgnored() {
        let bad = Array("pid=74877:time=1795543200:argv=bnZpbQ==:mac=\(String(repeating: "0", count: 64))".utf8)
        XCTAssertEqual(ProgramResume.verify(bad, token: token, now: now) { _ in nil }, .ignore)
    }

    func testMacNotLastIsIgnored() {
        let message = "pid=74877:time=\(now):argv=bnZpbQ=="
        let mac = SHA256.hex(Array((message + ":" + token).utf8))
        let bad = Array("mac=\(mac):\(message)".utf8)
        XCTAssertEqual(ProgramResume.verify(bad, token: token, now: now) { _ in nil }, .ignore)
    }

    func testStaleTimeIsIgnored() {
        XCTAssertEqual(verify("pid=74877:time=1000000000:clear=1"), .ignore)
    }

    func testTimeEarlierThanLastAcceptedIsIgnored() {
        XCTAssertEqual(verify("pid=74877:time=\(now):clear=1", lastTime: now + 1), .ignore)
    }

    func testRelativeProgramIsRejectedAndNamesOwner() {
        // "./run.sh" decodes from Li9ydW4uc2g=.
        XCTAssertEqual(verify("pid=74877:time=\(now):argv=Li9ydW4uc2g="), .reject(pid: 74877))
    }

    func testArgvAndClearTogetherAreRejected() {
        XCTAssertEqual(verify("pid=74877:time=\(now):argv=bnZpbQ==:clear=1"), .reject(pid: 74877))
    }

    func testUnknownNeedIsRejected() {
        XCTAssertEqual(verify("pid=74877:time=\(now):argv=bnZpbQ==:need=later"), .reject(pid: 74877))
    }

    func testRelativeCwdIsRejected() {
        // "project" decodes from cHJvamVjdA==.
        XCTAssertEqual(verify("pid=74877:time=\(now):argv=bnZpbQ==:cwd=cHJvamVjdA=="),
                       .reject(pid: 74877))
    }

    func testScannerFindsBodiesAcrossReadsAndTerminators() {
        var scanner = ProgramResume.Scanner()
        let first = Data("hello \u{1b}]7577;pid=1:ti".utf8)
        let second = Data("me=2:clear=1\u{1b}\\ after\u{1b}]7577;pid=3:time=4\u{7}".utf8)
        XCTAssertEqual(scanner.feed(first), [])
        XCTAssertEqual(scanner.feed(second), [
            Array("pid=1:time=2:clear=1".utf8),
            Array("pid=3:time=4".utf8),
        ])
    }

    func testScannerIgnoresOtherOSCs() {
        var scanner = ProgramResume.Scanner()
        XCTAssertEqual(scanner.feed(Data("\u{1b}]7;file:///x\u{7}\u{1b}]7577x".utf8)), [])
    }
}
