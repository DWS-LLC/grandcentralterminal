import XCTest
@testable import Common

final class WorkspaceResourcesTests: XCTestCase {
    func testRelatedViewportHintsStaySpecific() {
        let server = WorkspaceResources.hints(in: "service=Search-Index listening on http://127.0.0.1:49152\nPASS ready")
        let logs = WorkspaceResources.hints(in: "service: search-index origin=localhost:49152\nPASS /srv/index/logs")
        XCTAssertEqual(server.intersection(logs), ["service:search-index", "port:49152"])
        XCTAssertTrue(logs.contains("path:/srv/index/logs"))
        XCTAssertTrue(WorkspaceResources.hints(in: "PASS localhost:99999 https://example.net/status").isEmpty)
    }

    func testOldMovesKeepExistingPlacementAndPinnedPanesSurviveReload() throws {
        let id = PaneID()
        let rect = Rect(x: 0, y: 0, w: 500, h: 400)
        let move = try JSONDecoder().decode(MovePane.self, from: JSONEncoder().encode(MovePane(id: id, rect: rect)))
        XCTAssertNil(move.manualPlacement)
        let clear = try JSONDecoder().decode(MovePane.self, from: JSONEncoder().encode(
            MovePane(id: id, rect: rect, manualPlacement: false)))
        XCTAssertEqual(clear.manualPlacement, false)
        var pane = PaneMeta(id: id, rect: rect, name: "logs", cwd: "/srv", host: LocalHost, title: nil, exited: false)
        pane.manuallyPlaced = true
        XCTAssertTrue(try JSONDecoder().decode(PaneMeta.self, from: JSONEncoder().encode(pane)).manuallyPlaced)
    }
}
