import XCTest
@testable import Common

final class HudTests: XCTestCase {
    private let screen = Rect(x: 0, y: 0, w: 1000, h: 800)

    func testTopRightHugsItsCorner() {
        let hud = HudPlacement(corner: .topRight, dx: 10, dy: 20, w: 300, h: 200)
        XCTAssertEqual(hud.resolve(in: screen), Rect(x: 690, y: 580, w: 300, h: 200))
    }

    func testBottomLeftHugsItsCorner() {
        let hud = HudPlacement(corner: .bottomLeft, dx: 10, dy: 20, w: 300, h: 200)
        XCTAssertEqual(hud.resolve(in: screen), Rect(x: 10, y: 20, w: 300, h: 200))
    }

    func testAnchorHoldsWhenTheWindowGrows() {
        let hud = HudPlacement(corner: .topRight, dx: 10, dy: 20, w: 300, h: 200)
        let big = Rect(x: 0, y: 0, w: 2000, h: 1200)
        XCTAssertEqual(hud.resolve(in: big), Rect(x: 1690, y: 980, w: 300, h: 200))
    }

    func testShrunkWindowKeepsItOnScreen() {
        let hud = HudPlacement(corner: .bottomRight, dx: 10, dy: 10, w: 300, h: 200)
        let small = Rect(x: 0, y: 0, w: 250, h: 150)
        XCTAssertEqual(hud.resolve(in: small), Rect(x: 0, y: 0, w: 250, h: 150))
    }

    func testTooSmallIsRaisedToTheMinimum() {
        let hud = HudPlacement(corner: .topLeft, w: 10, h: 10)
        let r = hud.resolve(in: screen)
        XCTAssertEqual(r.w, HudPlacement.minW)
        XCTAssertEqual(r.h, HudPlacement.minH)
    }

    func testFromRoundTripsEveryCorner() {
        let rects = [
            Rect(x: 30, y: 600, w: 240, h: 150),   // top left
            Rect(x: 700, y: 620, w: 240, h: 150),  // top right
            Rect(x: 40, y: 25, w: 240, h: 150),    // bottom left
            Rect(x: 720, y: 30, w: 240, h: 150),   // bottom right
        ]
        let corners: [HudCorner] = [.topLeft, .topRight, .bottomLeft, .bottomRight]
        for (rect, corner) in zip(rects, corners) {
            let hud = HudPlacement.from(rect, in: screen)
            XCTAssertEqual(hud.corner, corner)
            XCTAssertEqual(hud.resolve(in: screen), rect)
        }
    }

    func testFromHonorsAViewportOrigin() {
        let inset = Rect(x: 0, y: 40, w: 1000, h: 760)
        let rect = Rect(x: 700, y: 60, w: 240, h: 150)
        let hud = HudPlacement.from(rect, in: inset)
        XCTAssertEqual(hud.corner, .bottomRight)
        XCTAssertEqual(hud.resolve(in: inset), rect)
    }

    func testCornerNamesParse() {
        XCTAssertEqual(HudCorner(name: "top-right"), .topRight)
        XCTAssertEqual(HudCorner(name: "BR"), .bottomRight)
        XCTAssertEqual(HudCorner(name: "bottomleft"), .bottomLeft)
        XCTAssertNil(HudCorner(name: "middle"))
    }

    func testPaneMetaWithoutHudDecodesAsNil() throws {
        let json = """
        {"id":"\(UUID().uuidString)","rect":{"x":0,"y":0,"w":10,"h":10},
         "cwd":"/","host":"local","exited":false}
        """
        let meta = try JSONDecoder().decode(PaneMeta.self, from: Data(json.utf8))
        XCTAssertNil(meta.hud)
    }

    func testPaneMetaKeepsItsHudThroughJSON() throws {
        var meta = PaneMeta(id: PaneID(), rect: Rect(x: 0, y: 0, w: 10, h: 10), name: nil,
                            cwd: "/", host: LocalHost, title: nil, exited: false)
        meta.hud = HudPlacement(corner: .topRight, w: 300, h: 200)
        let back = try JSONDecoder().decode(PaneMeta.self, from: JSONEncoder().encode(meta))
        XCTAssertEqual(back.hud, meta.hud)
    }
}
