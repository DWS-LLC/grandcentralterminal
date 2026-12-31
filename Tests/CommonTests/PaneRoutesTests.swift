import XCTest
@testable import Common

final class PaneRoutesTests: XCTestCase {
    private let leg = 0.28
    private let limit = 0.84

    private func rect(_ x: Double, _ y: Double, _ w: Double = 100, _ h: Double = 100) -> Rect {
        Rect(x: x, y: y, w: w, h: h)
    }

    private func plan(_ movers: [PaneRoutes.Mover], _ walls: [Rect] = []) -> [PaneRoutes.Track?] {
        PaneRoutes.plan(movers, around: walls, leg: leg, limit: limit)
    }

    // Samples the flight like the canvas does, but finer, and by a different
    // route than the planner's own math.
    private func check(_ movers: [PaneRoutes.Mover], _ walls: [Rect] = [], _ note: String = "",
                       line: UInt = #line) {
        let tracks = plan(movers, walls)
        let end = tracks.compactMap { $0?.end }.max() ?? 0
        XCTAssertLessThanOrEqual(end, limit + 1e-9, note, line: line)

        let frames = 240
        for f in 0...frames {
            let t = end * Double(f) / Double(frames)
            let now = zip(movers, tracks).map { m, track -> Rect in
                guard let p = track?.origin(at: t) else { return m.from }
                return rect(p.x + 0.05, p.y + 0.05, m.from.w - 0.1, m.from.h - 0.1)
            }
            for i in now.indices {
                guard tracks[i] != nil else { return XCTFail("\(note): \(i) has no way", line: line) }
                for j in 0..<i where Overlap.overlaps(now[i], now[j]) {
                    return XCTFail("\(note): \(i) hits \(j) at \(t)", line: line)
                }
                for w in walls where Overlap.overlaps(now[i], w) {
                    return XCTFail("\(note): \(i) hits a wall at \(t)", line: line)
                }
            }
        }
        for (m, track) in zip(movers, tracks) {
            XCTAssertEqual(track?.origin(at: 0), .init(x: m.from.x, y: m.from.y), note, line: line)
            XCTAssertEqual(track?.origin(at: end), .init(x: m.to.x, y: m.to.y), note, line: line)
        }
    }

    func testClearSkyIsAStraightLineInOneLeg() throws {
        let track = try XCTUnwrap(plan([.init(from: rect(0, 0), to: rect(1000, 500))])[0])
        XCTAssertEqual(track.end, leg, accuracy: 1e-9)
        XCTAssertEqual(track.origin(at: leg / 2), .init(x: 500, y: 250))
    }

    func testGoesAroundAWall() {
        check([.init(from: rect(0, 0), to: rect(1000, 0))], [rect(400, -300, 100, 700)])
    }

    func testSwapsAndRotations() {
        check([.init(from: rect(0, 0), to: rect(108, 0)), .init(from: rect(108, 0), to: rect(0, 0))], [], "swap")
        let ring = [rect(0, 0), rect(108, 0), rect(108, 108), rect(0, 108)]
        check(ring.indices.map { .init(from: ring[$0], to: ring[($0 + 1) % 4]) }, [], "ring")
    }

    // Every tile of a packed board to a random spot: no slack anywhere. Tiles
    // that already sit right may still have to make room.
    func testShufflesAPackedBoard() {
        var dice = SeededDice(state: 5)
        for round in 0..<25 {
            let board = (0..<9).map { rect(Double($0 % 3) * 108, Double($0 / 3) * 108) }
            let goals = board.shuffled(using: &dice)
            check(zip(board, goals).map { .init(from: $0, to: $1) }, [], "board \(round)")
        }
    }

    func testBoxedInPaneHasNoWay() {
        let box = [rect(-10, -210, 120, 200), rect(-10, 110, 120, 200), rect(-210, -210, 200, 520), rect(110, -210, 200, 520)]
        XCTAssertNil(plan([.init(from: rect(0, 0), to: rect(1000, 0))], box)[0])
    }

    // What ⌘⇧A does: any mess to its islands, and Undo back again.
    func testMessToIslandsAndBackA() { islands(seed: 11) }
    func testMessToIslandsAndBackB() { islands(seed: 12) }
    func testMessToIslandsAndBackC() { islands(seed: 13) }
    func testMessToIslandsAndBackD() { islands(seed: 14) }

    private func islands(seed: UInt64, rounds: Int = 30) {
        var dice = SeededDice(state: seed)
        for round in 0..<rounds {
            var panes = [IslandPane]()
            for _ in 0..<Int.random(in: 3...20, using: &dice) {
                let repo = "/w/" + ["api", "ui", "infra", "docs"].randomElement(using: &dice)!
                let spot = rect(.random(in: -6000...6000, using: &dice), .random(in: -4000...4000, using: &dice),
                                .random(in: 400...2500, using: &dice), .random(in: 300...1500, using: &dice))
                let clean = Overlap.resolve(spot, obstacles: panes.map(\.meta.rect), gap: 8)
                var meta = PaneMeta(id: PaneID(), rect: clean, name: nil, cwd: repo, host: LocalHost, title: nil, exited: false)
                meta.repoRoot = repo
                panes.append(IslandPane(meta))
            }
            let out = IslandLayout.place(IslandMap.chart(panes), panes: panes, anchor: 0,
                                         viewport: ArrangeSize(w: 1700, h: 1000), gap: 8)
            let trips = zip(panes.map(\.meta.rect), out).filter { $0 != $1 }
            let still = zip(panes.map(\.meta.rect), out).filter { $0 == $1 }.map(\.0)
            check(trips.map { .init(from: $0, to: $1) }, still, "arrange \(round)")
            check(trips.map { .init(from: $1, to: $0) }, still, "undo \(round)")
        }
    }
}

struct SeededDice: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state ^ (state >> 29)
    }
}
