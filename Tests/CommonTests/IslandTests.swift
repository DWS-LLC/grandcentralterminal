import XCTest
@testable import Common

final class IslandTests: XCTestCase {
    private let viewport = ArrangeSize(w: 1700, h: 1000)
    private let gap = 8.0

    private func pane(_ cwd: String, repo: String? = nil, parent: IslandPane? = nil, worktree: String? = nil,
                      at: (Double, Double) = (0, 0), size: (Double, Double) = (800, 500),
                      resources: Set<String> = [], group: GroupID? = nil) -> IslandPane {
        var meta = PaneMeta(id: PaneID(), rect: Rect(x: at.0, y: at.1, w: size.0, h: size.1), name: nil,
                            cwd: cwd, host: LocalHost, title: nil, exited: false)
        meta.repoRoot = repo
        meta.parent = parent?.meta.id
        meta.worktree = worktree
        return IslandPane(meta, signals: .init(resources: resources), group: group)
    }

    private func islands(_ panes: [IslandPane], trail: [IslandPane] = []) -> Set<Set<Int>> {
        Set(IslandMap.chart(panes, focusTrail: trail.map(\.meta.id)).islands.map { Set($0.panes) })
    }

    private func arrange(_ panes: [IslandPane], anchor: Int? = 0, obstacles: [Rect] = []) -> [Rect] {
        IslandLayout.place(IslandMap.chart(panes), panes: panes, anchor: anchor, obstacles: obstacles,
                           viewport: viewport, gap: gap)
    }

    private func moved(_ panes: [IslandPane], to rects: [Rect]) -> [IslandPane] {
        zip(panes, rects).map { pane, rect in
            var pane = pane
            pane.meta.rect = rect
            return pane
        }
    }

    // MARK: Map

    func testProjectsSplitEvenWhenOnePaneOpenedThemAll() {
        let root = pane("/Users/me")
        let api = pane("/w/api", repo: "/w/api", parent: root)
        let ui = pane("/w/ui", repo: "/w/ui", parent: root)
        let build = pane("/w/api/src", repo: "/w/api", parent: api)
        XCTAssertEqual(islands([root, api, ui, build]), [[0], [1, 3], [2]])
    }

    func testStrayJoinsWhoeverOpenedIt() {
        let api = pane("/w/api", repo: "/w/api")
        let shell = pane("/Users/me", parent: api, at: (9000, 0))
        let nested = pane("/tmp", parent: shell, at: (0, 9000))
        XCTAssertEqual(islands([api, shell, nested]), [[0, 1, 2]])
    }

    func testStrayJoinsByScreenContentAndPosition() {
        let api = pane("/Users/me/w/api", repo: "/Users/me/w/api")
        let ui = pane("/Users/me/w/ui", repo: "/Users/me/w/ui", at: (9000, 0))
        let hints = WorkspaceResources.hints(in: "me@mac ~/w/api/src $ make")
        let near = pane("/Users/me", at: (850, 0), resources: hints)
        let far = pane("/Users/me", at: (4500, 0), resources: hints)
        XCTAssertEqual(islands([api, ui, near]), [[0, 2], [1]])
        XCTAssertEqual(islands([api, ui, far]), [[0], [1], [2]], "a path alone is not enough")
    }

    func testStrayFollowsFocusHistoryUnlessItIsATie() {
        let api = pane("/w/api", repo: "/w/api")
        let ui = pane("/w/ui", repo: "/w/ui", at: (1700, 0))
        let shell = pane("/Users/me", at: (850, 0))
        let panes = [api, ui, shell]
        XCTAssertEqual(islands(panes, trail: [shell, api, shell, api]), [[0, 2], [1]])
        XCTAssertEqual(islands(panes, trail: [shell, api, shell, api, shell, ui, shell, ui, shell]), [[0], [1], [2]])
    }

    func testWorktreeStaysHomeUntilItHasPanesOfItsOwn() {
        let lead = pane("/w/api", repo: "/w/api")
        let agent = pane("/w/api-x", repo: "/w/api-x", parent: lead, worktree: "x")
        let tests = pane("/w/api-x", repo: "/w/api-x", parent: agent, worktree: "x")
        XCTAssertEqual(islands([lead, agent]), [[0, 1]])
        XCTAssertEqual(islands([lead, agent, tests]), [[0], [1, 2]])
        XCTAssertGreaterThan(IslandMap.chart([lead, agent, tests]).bonds[0][1], 0)
    }

    func testAgentsLeadTheirOwnFamilies() {
        let a = pane("/w/api", repo: "/w/api")
        let b = pane("/w/api", repo: "/w/api", parent: a)
        let aBuild = pane("/w/api", repo: "/w/api", parent: a)
        let bTests = pane("/w/api", repo: "/w/api", parent: b)
        let families = IslandMap.chart([a, b, aBuild, bTests]).islands[0].families
        XCTAssertEqual(families, [[[0], [2]], [[1], [3]]])
    }

    // MARK: Layout

    func testFocusedPaneHoldsStillAndExitedPanesGoLast() {
        let lead = pane("/w/api", repo: "/w/api", at: (123.25, -77.5))
        var dead = pane("/w/api", repo: "/w/api", parent: lead, at: (2000, 0))
        dead.meta.exited = true
        let live = pane("/w/api", repo: "/w/api", parent: lead, at: (5000, 4000))
        let out = arrange([lead, dead, live])
        XCTAssertEqual(out[0], lead.meta.rect)
        XCTAssertTrue((out[2].x, -out[2].y) < (out[1].x, -out[1].y), "live before dead")
    }

    func testGroupMovesAsABlock() {
        let group = GroupID()
        let api = pane("/w/api", repo: "/w/api")
        let a = pane("/w/ui", repo: "/w/ui", at: (9000, 9000), group: group)
        let b = pane("/w/ui", repo: "/w/ui", at: (9900, 9100), group: group)
        let out = arrange([api, a, b])
        XCTAssertNotEqual(out[1], a.meta.rect)
        XCTAssertEqual(out[2].x - out[1].x, 900, accuracy: 0.01)
        XCTAssertEqual(out[2].y - out[1].y, 100, accuracy: 0.01)
    }

    // Random messes: nothing overlaps, sizes survive, the anchor holds, and
    // a second press is a no-op, whichever pane has focus by then.
    // One seed per test, so `swift test --parallel` splits the work.
    func testAnyMessSettlesInOnePressA() { settle(seed: 42) }
    func testAnyMessSettlesInOnePressB() { settle(seed: 7) }
    func testAnyMessSettlesInOnePressC() { settle(seed: 1337) }
    func testAnyMessSettlesInOnePressD() { settle(seed: 90210) }

    private func settle(seed: UInt64, rounds: Int = 75) {
        var dice = SeededDice(state: seed)
        for round in 0..<rounds {
            var panes = [IslandPane]()
            for _ in 0..<Int.random(in: 2...24, using: &dice) {
                let repo = "/w/" + ["api", "ui", "ui-x", "infra", "docs"].randomElement(using: &dice)!
                let parent = Bool.random(using: &dice) ? panes.randomElement(using: &dice) : nil
                let stray = Int.random(in: 0..<5, using: &dice) == 0
                var next = pane(stray ? "/Users/me" : repo, repo: stray ? nil : repo, parent: parent,
                                at: (.random(in: -9000...9000, using: &dice), .random(in: -9000...9000, using: &dice)),
                                size: (.random(in: 400...3000, using: &dice), .random(in: 300...1800, using: &dice)))
                next.meta.exited = Int.random(in: 0..<4, using: &dice) == 0
                panes.append(next)
            }
            let anchor = Int.random(in: panes.indices, using: &dice)
            let wall = Rect(x: 20_000, y: 20_000, w: 500, h: 500)

            let out = arrange(panes, anchor: anchor, obstacles: [wall])
            XCTAssertEqual(out[anchor], panes[anchor].meta.rect, "round \(round)")
            for i in out.indices {
                XCTAssertEqual(out[i].w, panes[i].meta.rect.w)
                XCTAssertFalse(Overlap.overlaps(out[i], wall))
                for j in 0..<i { XCTAssertFalse(Overlap.overlaps(out[i], out[j]), "round \(round): \(i) on \(j)") }
            }

            XCTAssertEqual(islands(moved(panes, to: out)), islands(panes), "round \(round): islands changed")

            // Positions feed the map ("nearby"), so rerun it from scratch.
            let again = arrange(moved(panes, to: out), anchor: .random(in: panes.indices, using: &dice), obstacles: [wall])
            XCTAssertEqual(zip(again, out).filter { $0 != $1 }.count, 0, "round \(round) moved again")
        }
    }
}
