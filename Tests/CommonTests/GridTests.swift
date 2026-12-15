import XCTest
@testable import Common

final class GridTests: XCTestCase {
    private let m = CellMetrics(cellW: 8, cellH: 16, chromeW: 8, chromeH: 39)

    func testFrameAddsChrome() {
        XCTAssertEqual(m.frame(cols: 100, rows: 50), Extent(w: 808, h: 839))
    }

    func testStartupGridIncludesPaddingAndUsesHudSize() {
        let metrics = CellMetrics(cellW: 9.5, cellH: 20, chromeW: 24, chromeH: 51)
        let rect = Rect(x: 0, y: 0, w: 974, h: 791)
        XCTAssertEqual(metrics.terminalGrid(rect: rect), TerminalGrid(cols: 100, rows: 37))
        let hud = HudPlacement(corner: .topRight, w: 404, h: 100)
        XCTAssertEqual(metrics.terminalGrid(rect: rect, hud: hud), TerminalGrid(cols: 40, rows: 20))
    }

    func testImagePixelsUseWholeNativeCellsWithoutChrome() throws {
        let pixels = try XCTUnwrap(CellPixels(width: 19, height: 40))
        let cells = CellMetrics(cellW: 9.5, cellH: 20, chromeW: 24, chromeH: 51, cellPixels: pixels)
        let rect = Rect(x: 0, y: 0, w: 978, h: 800)
        let grid = cells.terminalGrid(rect: rect)
        XCTAssertEqual(grid.pixelWidth, 1900)
        XCTAssertEqual(grid.pixelHeight, 1480)
        let hud = cells.terminalGrid(rect: rect, hud: HudPlacement(corner: .topRight, w: 404, h: 100))
        XCTAssertEqual(hud.pixelWidth, 760)
        XCTAssertEqual(hud.pixelHeight, 800)

        let large = TerminalGrid(cols: .max, rows: .max, cellPixels: pixels)
        XCTAssertEqual(large.pixelWidth, .max)
        XCTAssertEqual(large.pixelHeight, .max)
    }

    func testAttachAndResizePreservePixelsAndReadOldMessages() throws {
        let id = PaneID()
        let grid = TerminalGrid(cols: 90, rows: 25, cellPixels: CellPixels(width: 17, height: 32))
        let data = try JSONEncoder().encode(AttachPane(id: id, grid: grid))
        let decoded = try JSONDecoder().decode(ResizePane.self, from: data)
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.grid, grid)
        let old = Data(#"{"id":"\#(id)","cols":90,"rows":25}"#.utf8)
        let legacy = try JSONDecoder().decode(AttachPane.self, from: old)
        XCTAssertEqual(legacy.grid, TerminalGrid(cols: 90, rows: 25))
        XCTAssertEqual(legacy.grid.pixelWidth, 0)
        XCTAssertEqual(legacy.grid.pixelHeight, 0)
    }

    func testPeerGridIsOptionalForOlderClients() throws {
        var request = CreatePane(rect: Rect(x: 0, y: 0, w: 808, h: 839))
        let old = try JSONEncoder().encode(request)
        XCTAssertNil(try JSONDecoder().decode(CreatePane.self, from: old).initialGrid)
        request.initialGrid = TerminalGrid(cols: 100, rows: 50, cellPixels: CellPixels(width: 18, height: 32))
        let data = try JSONEncoder().encode(request)
        XCTAssertEqual(try JSONDecoder().decode(CreatePane.self, from: data).initialGrid, request.initialGrid)
    }

    func testFloorIs20x20() {
        XCTAssertEqual(m.floor, Extent(w: 168, h: 359))
    }

    // The bug: cols,rows passed as points.
    func testPointsMistakenForCellsMiss() {
        let e = Extent(w: 120, h: 30)
        XCTAssertFalse(m.fits(e))
        XCTAssertEqual(m.grid(of: e).cols, 14)
        XCTAssertEqual(m.grid(of: e).rows, 0)
    }

    func testFloorItselfFits() {
        XCTAssertTrue(m.fits(m.floor))
        XCTAssertTrue(m.fits(Extent(w: m.floor.w - 0.3, h: m.floor.h)))
        XCTAssertFalse(m.fits(Extent(w: m.floor.w - m.cellW, h: m.floor.h)))
    }

    func testFlooredKeepsOriginGrowsOnlyShortAxes() {
        let r = m.floored(Rect(x: 5, y: 7, w: 900, h: 30))
        XCTAssertEqual(r, Rect(x: 5, y: 7, w: 900, h: 359))
    }

    func testEveryJobFits() {
        for job in Job.allCases {
            XCTAssertTrue(m.fits(m.frame(cols: job.cells.cols, rows: job.cells.rows)), job.rawValue)
        }
    }

    func testCellsParse() throws {
        let g = try Grid.cells("100,50")
        XCTAssertEqual(g.cols, 100)
        XCTAssertEqual(g.rows, 50)
        for bad in ["100", "100,50,1", "0,5", "-1,5", "1.5,5", "a,b", ""] {
            XCTAssertThrowsError(try Grid.cells(bad), bad)
        }
    }

    func testHudResolveHonorsFloor() {
        let hud = HudPlacement(corner: .topLeft, w: 100, h: 100)
        let r = hud.resolve(in: Rect(x: 0, y: 0, w: 2000, h: 1200), floor: m.floor)
        XCTAssertEqual(r.w, m.floor.w)
        XCTAssertEqual(r.h, m.floor.h)
    }

    // Old peers send no cells; new ones must still decode.
    func testWelcomeCellsOptional() throws {
        let old = try JSONDecoder().decode(Welcome.self, from: Data(#"{"version":12,"panes":[]}"#.utf8))
        XCTAssertNil(old.cells)

        let w = Welcome(panes: [], cells: m)
        let back = try JSONDecoder().decode(Welcome.self, from: JSONEncoder().encode(w))
        XCTAssertEqual(back.cells, m)
    }
}
