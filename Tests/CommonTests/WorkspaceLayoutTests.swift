import XCTest
@testable import Common

final class WorkspaceLayoutTests: XCTestCase {
    private func separated(_ a: Rect, _ b: Rect, gap: Double = 0) -> Bool {
        max(b.x - (a.x + a.w), a.x - (b.x + b.w),
            b.y - (a.y + a.h), a.y - (b.y + b.h)) >= gap
    }

    private func checkPlacement(_ result: [Rect], preserves original: [Rect], anchor: Int,
                                gap: Double, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(result.count, original.count, file: file, line: line)
        XCTAssertEqual(result[anchor].x.bitPattern, original[anchor].x.bitPattern, file: file, line: line)
        XCTAssertEqual(result[anchor].y.bitPattern, original[anchor].y.bitPattern, file: file, line: line)
        for (i, frame) in result.enumerated() {
            XCTAssertEqual(frame.w, original[i].w, file: file, line: line)
            XCTAssertEqual(frame.h, original[i].h, file: file, line: line)
            for other in result.prefix(i) {
                XCTAssertTrue(separated(frame, other, gap: gap), file: file, line: line)
            }
        }
    }

    func testMixedSizesFitViewportBetterThanTree() throws {
        let frames = [Rect(x: -0.0, y: 42, w: 620, h: 190),
                      Rect(x: 50, y: 40, w: 160, h: 320),
                      Rect(x: 100, y: 20, w: 170, h: 300),
                      Rect(x: 130, y: 10, w: 140, h: 310),
                      Rect(x: 200, y: 50, w: 210, h: 220)]
        let parents: [Int?] = [nil, 0, 0, 0, 1]
        let viewport = ArrangeSize(w: 1000, h: 650)
        let gap = 16.0
        let result = try XCTUnwrap(WorkspaceLayout.place(frames, anchor: 0, parents: parents,
                                                        obstacles: [], grouped: false, viewport: viewport, gap: gap))
        checkPlacement(result, preserves: frames, anchor: 0, gap: gap)
        func fit(_ rects: [Rect]) throws -> Double {
            let bounds = try XCTUnwrap(ArrangeEngine.bounds(rects))
            return max(bounds.w / viewport.w, bounds.h / viewport.h)
        }
        XCTAssertLessThan(try fit(result), try fit(TreeLayout.place(frames, parents: parents, gap: gap)))
    }

    func testGroupAvoidsObstacleInEmptySpaceOfPaneUnion() throws {
        let frames = [Rect(x: 0, y: 0, w: 100, h: 100), Rect(x: 100, y: 35, w: 60, h: 30)]
        let obstacles = [Rect(x: 125, y: 70, w: 10, h: 10), Rect(x: -40, y: 0, w: 24, h: 100)]
        let viewport = ArrangeSize(w: 600, h: 150)
        let implicit = try XCTUnwrap(WorkspaceLayout.place(frames, anchor: 0, parents: [nil, 0],
                                                          obstacles: obstacles, grouped: false, viewport: viewport, gap: 0))
        XCTAssertTrue(implicit.allSatisfy { pane in obstacles.allSatisfy { separated(pane, $0) } })
        let implicitBounds = try XCTUnwrap(GroupGeometry.bounds(frames: implicit))
        XCTAssertFalse(separated(implicitBounds, obstacles[0]))

        let grouped = try XCTUnwrap(WorkspaceLayout.place(frames, anchor: 0, parents: [nil, 0],
                                                         obstacles: obstacles, grouped: true, viewport: viewport, gap: 0))
        checkPlacement(grouped, preserves: frames, anchor: 0, gap: 0)
        let groupBounds = try XCTUnwrap(GroupGeometry.bounds(frames: grouped))
        XCTAssertTrue(obstacles.allSatisfy { separated(groupBounds, $0) })
    }

    func testGroupCannotExpandWhenObstaclesBoxInAnchor() throws {
        let anchor = Rect(x: 0, y: 0, w: 100, h: 100)
        let box = try XCTUnwrap(GroupGeometry.bounds(frames: [anchor]))
        let obstacles = [Rect(x: box.x - 50, y: box.y, w: 50, h: box.h),
                         Rect(x: box.x + box.w, y: box.y, w: 50, h: box.h),
                         Rect(x: box.x, y: box.y - 50, w: box.w, h: 50),
                         Rect(x: box.x, y: box.y + box.h, w: box.w, h: 50)]
        XCTAssertNil(WorkspaceLayout.place([anchor, Rect(x: 0, y: 0, w: 30, h: 30)],
                                           anchor: 0, parents: [nil, 0], obstacles: obstacles,
                                           grouped: true, viewport: ArrangeSize(w: 600, h: 400), gap: 12))
    }

    func testWorkerAnchorIsFixedAndRepeatedPlacementIsStable() throws {
        let frames = [Rect(x: 100, y: 100, w: 250, h: 180), Rect(x: 140, y: 120, w: 80, h: 90),
                      Rect(x: 120, y: 110, w: 120, h: 70)]
        func place(_ input: [Rect]) -> [Rect]? {
            WorkspaceLayout.place(input, anchor: 1, parents: [nil, 0, 1], obstacles: [], grouped: false,
                                  viewport: ArrangeSize(w: 400, h: 300), gap: 12)
        }
        let result = try XCTUnwrap(place(frames))
        checkPlacement(result, preserves: frames, anchor: 1, gap: 12)
        XCTAssertEqual(place(frames), result)
        XCTAssertEqual(place(result), result)
    }

    func testMixedPaneSlotsSurviveSmallUpwardWorkerDragsAndFocusChanges() throws {
        let frames = [Rect(x: 40, y: 42, w: 620, h: 190),      // editor (workspace lead)
                      Rect(x: 50, y: 40, w: 160, h: 320),     // terminal worker
                      Rect(x: 100, y: 20, w: 170, h: 300),    // terminal worker
                      Rect(x: 130, y: 10, w: 140, h: 310),    // notes
                      Rect(x: 200, y: 50, w: 210, h: 220)]    // browser
        let parents: [Int?] = [nil, 0, 0, 0, 1]
        let viewport = ArrangeSize(w: 1000, h: 650)
        func place(_ input: [Rect], focus: Int, previous: [Rect]? = nil) throws -> [Rect] {
            try XCTUnwrap(WorkspaceLayout.place(input, anchor: focus, lead: 0, parents: parents,
                                                obstacles: [], grouped: false, viewport: viewport,
                                                gap: 16, previous: previous))
        }

        var compacted = try place(frames, focus: 1)
        let accepted = compacted
        checkPlacement(compacted, preserves: frames, anchor: 1, gap: 16)
        let otherFocus = try place(frames, focus: 2)
        checkPlacement(otherFocus, preserves: frames, anchor: 2, gap: 16)
        for i in frames.indices {
            XCTAssertEqual(compacted[i].x - compacted[0].x, otherFocus[i].x - otherFocus[0].x)
            XCTAssertEqual(compacted[i].y - compacted[0].y, otherFocus[i].y - otherFocus[0].y)
        }

        for (worker, dy) in [(1, 3.0), (1, 4.0), (2, 3.0)] {
            compacted[worker].y += dy
            let result = try place(compacted, focus: worker, previous: accepted)
            checkPlacement(result, preserves: compacted, anchor: worker, gap: 0)
            XCTAssertEqual(result, compacted, "A small upward drag must not rearrange other panes")
            compacted = result
        }
    }

    func testSmallEditKeepsAcceptedSlotsEvenWhenRepackingCouldFitBetter() throws {
        let prior = [Rect(x: 0, y: 0, w: 100, h: 100), Rect(x: 0, y: 190, w: 100, h: 100),
                     Rect(x: 0, y: 300, w: 100, h: 100)]
        let blocker = Rect(x: 100, y: 0, w: 350, h: 130)
        let viewport = ArrangeSize(w: 450, h: 250)
        var nudged = prior
        nudged[2].y += 2
        func compact(previous: [Rect]? = nil) throws -> [Rect] {
            try XCTUnwrap(WorkspaceLayout.place(nudged, anchor: 1, lead: 0, parents: [nil, 0, 0],
                                                obstacles: [blocker], grouped: false, viewport: viewport,
                                                gap: 12, previous: previous))
        }
        XCTAssertNotEqual(try compact(), nudged)
        XCTAssertEqual(try compact(previous: prior), nudged)
    }

    func testSmallOverlapIsRepairedWithoutMovingFocusOrDistantPane() throws {
        let frames = [Rect(x: 0, y: 0, w: 100, h: 100), Rect(x: 98, y: 0, w: 60, h: 60),
                      Rect(x: 176, y: 0, w: 40, h: 45)]
        let result = try XCTUnwrap(WorkspaceLayout.place(frames, anchor: 1, lead: 0, parents: [nil, 0, 0],
                                                        obstacles: [], grouped: false,
                                                        viewport: ArrangeSize(w: 250, h: 100), gap: 16))
        checkPlacement(result, preserves: frames, anchor: 1, gap: 0)
        XCTAssertEqual(result[2], frames[2])
    }

    func testCompactionMovesOnlyTheOutlierAndIgnoresAMarginalGain() throws {
        let frames = [Rect(x: 0, y: 0, w: 100, h: 100), Rect(x: 112, y: 0, w: 100, h: 100),
                      Rect(x: 243, y: 0, w: 100, h: 100)]
        func compact(_ input: [Rect]) -> [Rect]? {
            WorkspaceLayout.place(input, anchor: 0, parents: [nil, 0, 0], obstacles: [], grouped: false,
                                  viewport: ArrangeSize(w: 500, h: 200), gap: 12)
        }

        let packed = try XCTUnwrap(compact(frames))
        checkPlacement(packed, preserves: frames, anchor: 0, gap: 12)
        XCTAssertEqual(packed[1], frames[1])
        XCTAssertEqual(packed[2], Rect(x: 224, y: 0, w: 100, h: 100))
        XCTAssertEqual(compact(packed), packed)

        var nudged = packed
        nudged[2].x = 234.5
        XCTAssertEqual(compact(nudged), nudged)
    }

    func testParkedPaneStaysPutEvenWhenItHasFocusOrIsTheLead() throws {
        let frames = [Rect(x: -0.0, y: 10, w: 100, h: 100), Rect(x: 5, y: 12, w: 70, h: 60),
                      Rect(x: 8, y: 15, w: 60, h: 50), Rect(x: 10_000, y: -8_000, w: 180, h: 180)]
        let blocker = Rect(x: 110, y: -20, w: 180, h: 140)
        func compact(_ input: [Rect], focus: Int, lead: Int, previous: [Rect]? = nil) throws -> [Rect] {
            try XCTUnwrap(WorkspaceLayout.place(input, anchor: focus, lead: lead, parents: [nil, 0, 0, 0],
                                                obstacles: [blocker], grouped: false,
                                                viewport: ArrangeSize(w: 400, h: 200), gap: 8,
                                                previous: previous, manual: [3]))
        }

        let packed = try compact(frames, focus: 0, lead: 0)
        checkPlacement(packed, preserves: frames, anchor: 0, gap: 8)
        XCTAssertEqual(packed[3], frames[3])
        XCTAssertTrue(packed.allSatisfy { separated($0, blocker) })
        let mainBounds = try XCTUnwrap(ArrangeEngine.bounds(Array(packed.prefix(3))))
        XCTAssertLessThan(mainBounds.w, 300)
        XCTAssertLessThan(mainBounds.h, 200)
        for lead in [0, 3] {
            let focused = try compact(frames, focus: 3, lead: lead)
            checkPlacement(focused, preserves: frames, anchor: 3, gap: 8)
            XCTAssertEqual(focused, packed)
        }

        var dragged = packed
        dragged[3].x += 700
        dragged[3].y -= 500
        XCTAssertEqual(try compact(dragged, focus: 3, lead: 0, previous: packed), dragged)
    }

    func testOverlapWithManuallyDraggedPaneMovesOnlyTheAutomaticPane() throws {
        let frames = [Rect(x: 0, y: 0, w: 100, h: 100), Rect(x: 112, y: 0, w: 40, h: 40),
                      Rect(x: 149, y: 0, w: 60, h: 70), Rect(x: 0, y: 112, w: 80, h: 50)]
        let result = try XCTUnwrap(WorkspaceLayout.place(frames, anchor: 0, parents: [nil, 0, 0, 0],
                                                        obstacles: [], grouped: false,
                                                        viewport: ArrangeSize(w: 400, h: 200), gap: 12,
                                                        manual: [2]))
        checkPlacement(result, preserves: frames, anchor: 0, gap: 0)
        XCTAssertEqual(result[1], Rect(x: 109, y: 0, w: 40, h: 40))
        XCTAssertEqual(result[2], frames[2])
        XCTAssertEqual(result[3], frames[3])

        let focused = try XCTUnwrap(WorkspaceLayout.place(frames, anchor: 2, lead: 1, parents: [nil, 0, 0, 0],
                                                         obstacles: [], grouped: false,
                                                         viewport: ArrangeSize(w: 400, h: 200), gap: 12,
                                                         manual: [2]))
        checkPlacement(focused, preserves: frames, anchor: 2, gap: 0)
        XCTAssertEqual(focused, result)
    }

    func testParkedPaneStillExtendsGroupedCollisionBounds() {
        let frames = [Rect(x: 0, y: 0, w: 100, h: 100), Rect(x: 500, y: 0, w: 80, h: 80)]
        let blocker = Rect(x: 250, y: 40, w: 30, h: 30)
        XCTAssertNil(WorkspaceLayout.place(frames, anchor: 0, parents: [nil, 0], obstacles: [blocker],
                                           grouped: true, viewport: ArrangeSize(w: 400, h: 200),
                                           gap: 8, manual: [1]))
    }

    func testGroupCanPackIntoItsOnlyLegalSlotsWithoutPreferredGap() throws {
        let anchor = Rect(x: 0, y: 0, w: 100, h: 100)
        let worker = Rect(x: 0, y: 0, w: 30, h: 100)
        let frames = [anchor, worker, worker]
        let box = try XCTUnwrap(GroupGeometry.bounds(frames: [anchor]))
        let obstacles = [Rect(x: box.x - 50, y: box.y, w: 50, h: box.h),
                         Rect(x: box.x + box.w + 60, y: box.y, w: 50, h: box.h),
                         Rect(x: box.x, y: box.y - 50, w: box.w + 60, h: 50),
                         Rect(x: box.x, y: box.y + box.h, w: box.w + 60, h: 50)]
        let packed = try XCTUnwrap(WorkspaceLayout.place(frames, anchor: 0, parents: [nil, 0, 0],
                                                        obstacles: obstacles, grouped: true,
                                                        viewport: ArrangeSize(w: 400, h: 200), gap: 12))
        checkPlacement(packed, preserves: frames, anchor: 0, gap: 0)
        let groupBounds = try XCTUnwrap(GroupGeometry.bounds(frames: packed))
        XCTAssertTrue(obstacles.allSatisfy { separated(groupBounds, $0) })
    }
}
