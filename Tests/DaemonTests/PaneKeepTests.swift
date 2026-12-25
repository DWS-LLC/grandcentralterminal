import XCTest
import Common
@testable import gctd

// Which exits leave the pane on the canvas, marked dead.
final class PaneKeepTests: XCTestCase {
    private let notFound: Int32 = 127
    private let interrupted: Int32 = 130
    private let terminated: Int32 = 143

    private func pane(_ command: String?) -> Pane {
        Pane(meta: PaneMeta(id: PaneID(), rect: Rect(x: 0, y: 0, w: 800, h: 500), name: nil,
                            cwd: "/", host: LocalHost, title: nil, exited: false), command: command)
    }

    func testFailedCommandStays() {
        XCTAssertTrue(pane("make").stays(after: notFound))
        XCTAssertTrue(pane("make").stays(after: terminated))
    }

    func testSuccessInterruptAndUnknownClose() {
        for status in [0, interrupted, ExitUnknown] {
            XCTAssertFalse(pane("make").stays(after: status))
        }
    }

    // A shell exits with its last command's status; that isn't a failure.
    func testShellAlwaysCloses() {
        XCTAssertFalse(pane(nil).stays(after: notFound))
    }

    func testKeepOpenAlwaysStays() {
        let kept = pane("make")
        kept.keepOpen = true
        XCTAssertTrue(kept.stays(after: 0))
    }
}
