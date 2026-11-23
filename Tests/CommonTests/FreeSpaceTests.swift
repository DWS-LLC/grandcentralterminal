import XCTest
@testable import Common

final class FreeSpaceTests: XCTestCase {
    private let view = Rect(x: 0, y: 0, w: 1000, h: 800)
    private let content = Extent(w: 400, h: 300)

    private func free(_ obstacles: [Rect], _ size: Extent? = nil) -> Rect {
        FreeSpace.rect(in: view, avoiding: obstacles, for: size ?? content)
    }

    func testNothingInTheWayLeavesTheViewport() {
        XCTAssertEqual(free([]), view)
    }

    func testObstacleOutsideTheViewportIsIgnored() {
        XCTAssertEqual(free([Rect(x: 2000, y: 0, w: 100, h: 100)]), view)
    }

    func testTouchingEdgeIsNotInTheWay() {
        XCTAssertEqual(free([Rect(x: -100, y: 0, w: 100, h: 800)]), view)
    }

    func testLeftSidebarLeavesTheRest() {
        let sidebar = Rect(x: 0, y: 0, w: 200, h: 800)
        XCTAssertEqual(free([sidebar]), Rect(x: 200, y: 0, w: 800, h: 800))
    }

    func testStackedLeftHudsAreOneSidebar() {
        // Tall content: the strip beside the stack wins over the one under it.
        let a = Rect(x: 16, y: 664, w: 340, h: 120)
        let b = Rect(x: 16, y: 528, w: 340, h: 120)
        let r = free([a, b], Extent(w: 200, h: 600))
        XCTAssertEqual(r, Rect(x: 356, y: 0, w: 644, h: 800))
    }

    func testWideContentCanLandUnderTheStack() {
        // Wide content zooms more in the full-width strip under the sidebar.
        let a = Rect(x: 16, y: 664, w: 340, h: 120)
        let b = Rect(x: 16, y: 528, w: 340, h: 120)
        XCTAssertEqual(free([a, b]), Rect(x: 0, y: 0, w: 1000, h: 528))
    }

    func testLeftColumnPlusBottomRowLeavesTheBigCorner() {
        let column = Rect(x: 0, y: 200, w: 300, h: 600)
        let row = Rect(x: 0, y: 0, w: 1000, h: 200)
        XCTAssertEqual(free([column, row]), Rect(x: 300, y: 200, w: 700, h: 600))
    }

    func testThePickIsTheTallerStripForTheSameContent() {
        let high = Rect(x: 0, y: 500, w: 1000, h: 100)
        XCTAssertEqual(free([high]), Rect(x: 0, y: 0, w: 1000, h: 500))

        let low = Rect(x: 0, y: 200, w: 1000, h: 100)
        XCTAssertEqual(free([low]), Rect(x: 0, y: 300, w: 1000, h: 500))
    }

    func testSliverFallsBackToTheViewport() {
        let wall = Rect(x: 0, y: 0, w: 900, h: 800)
        XCTAssertEqual(free([wall]), view)
    }

    func testViewportWithOriginIsRespected() {
        let inset = Rect(x: 0, y: 40, w: 1000, h: 760)
        let hud = Rect(x: 0, y: 40, w: 200, h: 760)
        XCTAssertEqual(FreeSpace.rect(in: inset, avoiding: [hud], for: content),
                       Rect(x: 200, y: 40, w: 800, h: 760))
    }

    func testManyObstaclesStillAnswer() {
        let row = (0..<12).map { Rect(x: Double($0) * 10, y: 0, w: 8, h: 50) }
        let r = free(row)
        XCTAssertGreaterThan(r.w, 0)
        XCTAssertGreaterThan(r.h, 0)
    }
}
