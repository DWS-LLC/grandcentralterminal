import XCTest
@testable import Common

// Where `gctd open` lands from a grouped pane: beside siblings, never on them.
final class JoinObstaclesTests: XCTestCase {
    private let caller = PaneID(), sibling = PaneID(), loose = PaneID(), foreign = PaneID()
    private let task = GroupID(), other = GroupID()
    private let slot = Rect(x: 800, y: 0, w: 800, h: 500)

    private var panes: [PaneID: Rect] {
        [caller: Rect(x: 0, y: 0, w: 800, h: 500), sibling: slot,
         loose: Rect(x: 0, y: 2000, w: 800, h: 500),
         foreign: Rect(x: 5000, y: 0, w: 800, h: 500)]
    }

    private var groups: [GroupID: GroupMeta] {
        [task: GroupMeta(id: task, members: [caller, sibling]),
         other: GroupMeta(id: other, members: [foreign])]
    }

    private func obstacles(allowOverlap: Bool = false, floating: Set<PaneID> = []) -> [Rect] {
        GroupLayout.joinObstacles(joining: task, paneRects: panes, groups: groups,
                                  allowOverlap: allowOverlap, floating: floating)
    }

    func testSecondSplitClearsTheFirst() {
        let found = obstacles()
        let placed = Overlap.resolve(slot, obstacles: found, gap: 16)

        XCTAssertFalse(found.contains { Overlap.overlaps(placed, $0) })
        XCTAssertFalse(found.contains(panes[loose]!), "the join shoves loose panes; they don't deflect it")
    }

    func testOverlapPolicyAndFloatersFreeTheSlot() {
        XCTAssertFalse(obstacles(allowOverlap: true).contains(slot))
        XCTAssertFalse(obstacles(floating: [sibling]).contains(slot))
        XCTAssertEqual(obstacles(allowOverlap: true).count, 1, "foreign groups always block")
    }
}
