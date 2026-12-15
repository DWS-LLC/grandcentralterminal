import Foundation
import XCTest
@testable import gctd

final class RingTests: XCTestCase {
    private let esc = "\u{1b}"
    private let codex = "\u{1b}[?1049h\u{1b}[?1007l\u{1b}[?1000h\u{1b}[?1002h\u{1b}[?1003h\u{1b}[?1006h"
    private let restored = "\u{1b}[?1049h\u{1b}[?1003h\u{1b}[?1006h\u{1b}[?1007l"

    func testReattachAfterScrollbackWrap() {
        let ring = Ring(cap: 8 << 20)
        let text = Data(repeating: 0x20, count: 8 << 20)
        ring.append(Data(codex.utf8))
        XCTAssertEqual(ring.snapshot(forReplay: true), Data(codex.utf8))
        ring.append(text)
        XCTAssertEqual(ring.count, text.count)
        XCTAssertEqual(ring.dropped, UInt64(codex.utf8.count))
        XCTAssertEqual(ring.snapshot(), text)
        XCTAssertEqual(ring.snapshot(forReplay: true), Data(restored.utf8) + text)
        XCTAssertEqual(ring.snapshot(), text)
    }

    func testEveryCutThroughPrivateModeAndReset() {
        for command in ["\(esc)[?1003;1006h", "\(esc)[?1003l", "\(esc)c"] {
            let bytes = Data(command.utf8)
            for cut in 0..<bytes.count {
                let ring = Ring(cap: bytes.count - cut)
                for byte in bytes { ring.append(Data([byte])) }
                XCTAssertEqual(ring.snapshot(), bytes.suffix(bytes.count - cut))
                XCTAssertEqual(ring.snapshot(forReplay: true), bytes, "cut \(cut) in \(command.debugDescription)")
            }
        }
    }

    func testRetainedChangesApplyAfterEvictedModes() {
        let off = "\(esc)[?1006;1003;1049l\(esc)[?1007h"
        let ring = Ring(cap: off.utf8.count)
        ring.append(Data((codex + off).utf8))
        XCTAssertEqual(ring.snapshot(forReplay: true), Data((restored + off).utf8))
        let text = Data(repeating: 0x2e, count: off.utf8.count)
        ring.append(text)
        XCTAssertEqual(ring.snapshot(forReplay: true), Data("\(esc)[?1007h".utf8) + text)
    }

    func testResetAndProxyResyncForgetMouseState() {
        let ring = Ring(cap: 1)
        ring.append(Data((codex + "\(esc)cX").utf8))
        XCTAssertEqual(ring.snapshot(forReplay: true), Data("X".utf8))
        ring.append(Data((codex + "Y").utf8))
        XCTAssertEqual(ring.snapshot(forReplay: true), Data((restored + "Y").utf8))
        ring.reset()
        ring.append(Data("Z".utf8))
        XCTAssertEqual(ring.snapshot(forReplay: true), Data("Z".utf8))
    }

    func testSwitchTrackingAndEncodingAcrossReads() {
        let ring = Ring(cap: 3)
        let changes = "\(esc)[?1003;1006h\(esc)[?1002;1016h"
        // Include a partial eviction from a slice with nonzero startIndex.
        ring.append(Data(("!" + changes + "OK!").utf8).dropFirst())
        XCTAssertEqual(ring.snapshot(forReplay: true), Data("\(esc)[?1002h\(esc)[?1016hOK!".utf8))
        for byte in "\(esc)[?1002;1016loff".utf8 { ring.append(Data([byte])) }
        XCTAssertEqual(ring.snapshot(forReplay: true), Data("off".utf8))
    }

    func testIgnoresOtherControlsAndStringPayloads() {
        let ring = Ring(cap: 1)
        let controls = "\(esc)]0;\(codex)\u{7}\(esc)P\(codex)\(esc)\\\(esc)[?25h\(esc)[?2026h"
        let malformed = "\(esc)[?" + String(repeating: "0", count: 200) + "1000h"
        ring.append(Data((controls + malformed + "X").utf8))
        XCTAssertEqual(ring.snapshot(forReplay: true), Data("X".utf8))
        // A cut just after ESC must not reconstruct an OSC on attach.
        let osc = Ring(cap: 4)
        osc.append(Data("\(esc)]0;a".utf8))
        XCTAssertEqual(osc.snapshot(forReplay: true), Data("]0;a".utf8))
    }
}
