import AppKit
import XCTest
import Common
@testable import GrandCentralTerminal

final class DeadPaneTests: XCTestCase {
    @MainActor
    func testDeadOverlayFollowsExit() throws {
        let pane = PaneView(meta: PaneMeta(id: PaneID(), rect: Rect(x: 0, y: 0, w: 808, h: 549), name: "build",
                                           cwd: "/", host: LocalHost, title: nil, exited: false))
        let labels = { pane.layer?.sublayers?.compactMap { $0 as? CATextLayer } ?? [] }
        let dead = try XCTUnwrap(labels().first { $0.string as? String == "dead" })
        XCTAssertTrue(dead.isHidden)

        pane.markEnded()
        XCTAssertFalse(dead.isHidden)
        XCTAssertEqual(dead.frame.midY, pane.surfaceHostView.frame.midY, accuracy: 1)
    }
}
