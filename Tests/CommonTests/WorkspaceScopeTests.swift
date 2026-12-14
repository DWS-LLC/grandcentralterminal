import XCTest
@testable import Common

final class WorkspaceScopeTests: XCTestCase {
    private func pane(_ cwd: String, parent: PaneID? = nil, repo: String? = nil,
                      worktree: String? = nil, proc: String? = nil, title: String? = nil,
                      x: Double = 0, host: String = LocalHost, exited: Bool = false,
                      floating: Bool = false) -> PaneMeta {
        var meta = PaneMeta(id: PaneID(), rect: Rect(x: x, y: 0, w: 100, h: 100),
                            name: nil, cwd: cwd, host: host, title: title, exited: exited, floating: floating)
        meta.parent = parent
        meta.repoRoot = repo
        meta.worktree = worktree
        meta.proc = proc
        return meta
    }

    private func scope(_ focus: PaneMeta, _ panes: [PaneMeta], grouped: Set<PaneID> = [],
                       trail: [PaneID] = [], signals: [PaneID: WorkspaceScope.Signals] = [:],
                       previous: [Set<PaneID>] = []) -> Set<PaneID> {
        WorkspaceScope.infer(from: focus.id, panes: Dictionary(uniqueKeysWithValues: panes.map { ($0.id, $0) }),
                             excluding: grouped, focusTrail: trail, signals: signals, previous: previous)
    }

    private func explain(_ focus: PaneMeta, _ panes: [PaneMeta], grouped: Set<PaneID> = [],
                         trail: [PaneID] = [], signals: [PaneID: WorkspaceScope.Signals] = [:],
                         previous: [Set<PaneID>] = []) -> WorkspaceScope.Explanation {
        WorkspaceScope.explain(from: focus.id, panes: Dictionary(uniqueKeysWithValues: panes.map { ($0.id, $0) }),
                               excluding: grouped, focusTrail: trail, signals: signals, previous: previous)
    }

    func testExplanationShowsSuccessfulJoinsAndTreatsProximityAsRankingOnly() {
        let lead = pane("/work/api", repo: "/work/api")
        let helper = pane("/work/api", parent: lead.id, repo: "/work/api")
        let leaf = pane("/work/api", parent: helper.id, repo: "/work/api")
        let neighbor = pane("/work/api", repo: "/work/api")
        let unrelated = pane("/work/api", parent: neighbor.id, repo: "/work/api", x: 1000)
        let report = explain(lead, [lead, helper, leaf, neighbor, unrelated])

        XCTAssertEqual(report.members, [lead.id, helper.id, leaf.id])
        XCTAssertEqual(Set(report.links.map { Set([$0.a, $0.b]) }), [[lead.id, helper.id], [helper.id, leaf.id]])
        for link in report.links {
            XCTAssertTrue(link.signals.contains("Direct launch (+6)"))
            XCTAssertTrue(link.signals.contains("Nearby (ranking only) (+1)"))
        }
        XCTAssertEqual(report.excluded[neighbor.id], "No reliable evidence")
    }

    func testExplanationDistinguishesExplicitBoundariesAndInferenceVetoes() {
        let lead = pane("/work/api", repo: "/work/api")
        let distant = pane("/work/api", parent: lead.id, repo: "/work/api", x: 1000)
        let other = pane("/work/ui", parent: lead.id, repo: "/work/ui")
        let floating = pane("/work/api", parent: lead.id, floating: true)
        let all = [lead, distant, other, floating]
        let signals = [distant.id: WorkspaceScope.Signals(manuallyPlaced: true)]
        let report = explain(lead, all, signals: signals)
        XCTAssertEqual(report.members, [lead.id])
        XCTAssertEqual(report.excluded, [distant.id: "Manual distance veto", other.id: "Different projects",
                                         floating.id: "Floating pane"])
        XCTAssertEqual(explain(lead, all, grouped: [other.id], signals: signals).excluded[other.id], "Explicit group")

        let retained = explain(lead, all, signals: signals, previous: [[lead.id, distant.id]])
        XCTAssertEqual(retained.members, [lead.id, distant.id])
        XCTAssertEqual(retained.links.map(\.signals), [["Retained previous membership"]])
    }

    func testExplanationReportsProjectVetoThroughAnIncludedHelper() {
        let shared = pane("/work")
        let lead = pane("/work/api", parent: shared.id, repo: "/work/api")
        let other = pane("/work/ui", parent: shared.id, repo: "/work/ui")
        let report = explain(lead, [lead, shared, other], previous: [[lead.id, shared.id]])

        XCTAssertEqual(report.members, [lead.id, shared.id])
        XCTAssertEqual(report.excluded[other.id], "Workspace project conflict")
    }

    func testExplanationShowsFocusAndTerminalEvidenceWithoutResourceValues() {
        let lead = pane("/work/api", repo: "/work/api")
        let peer = pane("/work/api", repo: "/work/api")
        let secret = "terminal:private-value"
        let signals = [lead.id: WorkspaceScope.Signals(resources: [secret], lastInput: 100),
                       peer.id: WorkspaceScope.Signals(resources: [secret], lastInput: 110)]
        let trail = [lead.id, peer.id, lead.id, peer.id, lead.id]
        let report = explain(lead, [lead, peer], trail: trail, signals: signals)
        XCTAssertEqual(report.members, [lead.id, peer.id])
        XCTAssertEqual(report.members, scope(lead, [lead, peer], trail: trail, signals: signals))
        XCTAssertEqual(report.links.first?.signals, ["Same project (+4)", "Repeated focus round trips (+5)",
                                                    "Shared terminal resource hash (+4)", "Recent paired input (+2)",
                                                    "Nearby (ranking only) (+1)"])
    }

    func testIndependentRootStaysSeparateEvenWithIdenticalContextAndFocusSwitches() {
        let root = pane("/src/api", repo: "/src/api", proc: "claude", title: "Upgrade API")
        let blank = pane("/src/api", repo: "/src/api", proc: "claude", title: "Upgrade API")
        let worker = pane("/src/api/tests", parent: root.id, repo: "/src/api")
        let all = [root, blank, worker]
        XCTAssertEqual(scope(worker, all, trail: [root.id, blank.id, root.id]), [root.id, worker.id])
        XCTAssertEqual(scope(blank, all), [blank.id])
    }

    func testExplicitGroupAndDifferentReposAreBoundariesButLinkedWorktreeIsKept() {
        let root = pane("/src/api", repo: "/src/api")
        let separate = pane("/src/ui", parent: root.id, repo: "/src/ui")
        let linked = pane("/src/api-migration", parent: root.id, repo: "/src/api-migration", worktree: "migration")
        let grouped = pane("/src/api", parent: root.id, repo: "/src/api")
        let all = [root, separate, linked, grouped]
        XCTAssertEqual(scope(root, all, grouped: [grouped.id], trail: [root.id, separate.id, root.id]),
                       [root.id, linked.id])
        XCTAssertEqual(scope(separate, all), [separate.id])
    }

    func testDisjointUnversionedPathsNeedTaskOrRoundTripEvidence() {
        let root = pane("/work/one", proc: "claude", title: "⠂ Upgrade API")
        let withTask = pane("/work/two", parent: root.id, proc: "node /bin/codex", title: "Upgrade API")
        let withSwitches = pane("/work/three", parent: root.id, proc: "claude", title: "Claude Code")
        let all = [root, withTask, withSwitches]
        XCTAssertEqual(scope(root, all, trail: [root.id, withSwitches.id]), [root.id, withTask.id])
        XCTAssertEqual(scope(root, all, trail: [root.id, withSwitches.id, root.id]),
                       [root.id, withTask.id, withSwitches.id])
    }

    func testMissingParentOnlyGroupsContextCompatibleSiblings() {
        let orphan = PaneID()
        let first = pane("/work/api", parent: orphan, repo: "/work/api")
        let second = pane("/work/api/tests", parent: orphan, repo: "/work/api")
        let unrelated = pane("/work/ui", parent: orphan, repo: "/work/ui")
        XCTAssertEqual(scope(first, [unrelated, second, first]), [first.id, second.id])
    }

    func testIndependentRootsNeedExplicitTaskAndRepeatedDeliberateVisits() {
        let lead = pane("/work/api", repo: "/work/api")
        let peer = pane("/work/api", repo: "/work/api")
        let helper = pane("/work/api/tests", parent: peer.id, repo: "/work/api")
        let all = [lead, peer, helper]
        let task = [lead.id: WorkspaceScope.Signals(task: "Upgrade API"),
                    peer.id: WorkspaceScope.Signals(task: "  upgrade  API ")]
        let visits = [lead.id, peer.id, lead.id, peer.id, lead.id]

        XCTAssertEqual(scope(lead, all, trail: Array(visits.prefix(3)), signals: task), [lead.id])
        for focus in all {
            XCTAssertEqual(scope(focus, Array(all.reversed()), trail: visits, signals: task), [lead.id, peer.id, helper.id])
        }
    }

    func testIndependentRootsCanPairThroughTaskResourceAndInputButNotGenericOrCommonHints() {
        let lead = pane("/work/api", repo: "/work/api", proc: "codex")
        let peer = pane("/work/api", repo: "/work/api", proc: "codex")
        let other = pane("/work/api", repo: "/work/api")
        let all = [lead, peer, other]
        let resource: Set<String> = ["service:billing-preview"]
        func hints(task: String, secondInput: Double? = 115, common: Bool = false) -> [PaneID: WorkspaceScope.Signals] {
            [lead.id: .init(task: task, resources: resource, lastInput: 100, openedAt: 90),
             peer.id: .init(task: task, resources: resource, lastInput: secondInput, openedAt: 92),
             other.id: .init(resources: common ? resource : [])]
        }
        XCTAssertEqual(scope(lead, all, signals: hints(task: "Upgrade API")), [lead.id, peer.id])
        XCTAssertEqual(scope(lead, all, signals: hints(task: "Upgrade API", secondInput: nil)), [lead.id])
        XCTAssertEqual(scope(lead, all, signals: hints(task: "Upgrade API", common: true)), [lead.id])
        var stale = hints(task: "Upgrade API")
        stale[other.id]?.lastInput = 1_000
        XCTAssertEqual(scope(lead, all, signals: stale), [lead.id])
        let visits = [lead.id, peer.id, lead.id, peer.id, lead.id]
        XCTAssertEqual(scope(lead, all, trail: visits, signals: hints(task: "Codex", common: true)), [lead.id])
    }

    func testAmbiguousGenericParentDoesNotMergeCompetingTasks() {
        let launcher = pane("/work/api", repo: "/work/api")
        let first = pane("/work/api", parent: launcher.id, repo: "/work/api", proc: "codex", title: "Upgrade API")
        let second = pane("/work/api", parent: launcher.id, repo: "/work/api", proc: "codex", title: "Update docs")
        let helper = pane("/work/api", parent: first.id, repo: "/work/api")
        let all = [launcher, first, second, helper]
        XCTAssertEqual(scope(first, all), [first.id, helper.id])
        XCTAssertEqual(scope(second, Array(all.reversed())), [second.id])
        XCTAssertEqual(scope(launcher, all), [launcher.id])
        let report = explain(launcher, all)
        XCTAssertEqual(report.excluded[first.id], "Ambiguous competing tasks")
        XCTAssertEqual(report.excluded[second.id], "Ambiguous competing tasks")

        let trail = [launcher.id, first.id, launcher.id, first.id, launcher.id]
        XCTAssertEqual(scope(launcher, all, trail: trail), [launcher.id, first.id, helper.id])
        XCTAssertEqual(scope(second, all, trail: trail), [second.id])
    }

    func testPriorMembershipOutlastsDriftAndManualSeparationButNotProjectOrGroupBoundaries() {
        let lead = pane("/work/api", repo: "/work/api", proc: "codex", title: "Upgrade API")
        let moved = pane("/work/api", parent: lead.id, repo: "/work/api", x: 1_000)
        var drifted = moved
        drifted.proc = "claude"
        drifted.title = "Inspect parser"
        let signals = [moved.id: WorkspaceScope.Signals(manuallyPlaced: true)]
        let previous: [Set<PaneID>] = [[lead.id, moved.id]]
        XCTAssertEqual(scope(lead, [lead, moved], signals: signals), [lead.id])
        XCTAssertEqual(scope(lead, [lead, moved]), [lead.id, moved.id])
        XCTAssertEqual(scope(drifted, [lead, drifted], signals: signals, previous: previous), [lead.id, moved.id])
        XCTAssertEqual(scope(lead, [lead, drifted], grouped: [moved.id], signals: signals, previous: previous), [lead.id])
        XCTAssertEqual(scope(drifted, [lead, drifted], grouped: [moved.id], previous: previous), [])

        drifted.repoRoot = "/work/ui"
        drifted.cwd = "/work/ui"
        XCTAssertEqual(scope(drifted, [lead, drifted], signals: signals, previous: previous), [moved.id])
    }

    func testUnknownCheckoutCannotBridgeKnownProjects() {
        let shared = pane("/work")
        let first = pane("/work/api", parent: shared.id, repo: "/work/api")
        let second = pane("/work/ui", parent: shared.id, repo: "/work/ui")
        let all = [shared, first, second]
        XCTAssertFalse(scope(first, all).contains(second.id))
        XCTAssertFalse(scope(second, all).contains(first.id))
        XCTAssertFalse(scope(first, all, previous: [[shared.id, first.id, second.id]]).contains(second.id))
    }

    func testNestedWorkersUseTaskContextAndLinkedCheckoutKeepsItsHelpers() {
        let lead = pane("/code/api", repo: "/code/api", proc: "codex", title: "Upgrade API")
        let checkout = pane("/trees/api-migration", parent: lead.id, repo: "/trees/api-migration", worktree: "migration")
        let worker = pane("/trees/api-migration/tests", parent: checkout.id, repo: "/trees/api-migration",
                          worktree: "migration", proc: "claude", title: "Upgrade API")
        let nested = pane("/tmp/harness", parent: worker.id, proc: "codex", title: "Upgrade API")
        let unrelatedTree = pane("/trees/ui-migration", parent: lead.id, repo: "/trees/ui-migration", worktree: "migration")
        XCTAssertEqual(scope(nested, [lead, checkout, worker, nested, unrelatedTree]), [lead.id, checkout.id, worker.id, nested.id])
    }

    func testExitedParentDoesNotPreventContextCompatibleSiblingsFromConnecting() {
        let launcher = pane("/work/ui", repo: "/work/ui", exited: true)
        let first = pane("/work/api", parent: launcher.id, repo: "/work/api")
        let second = pane("/work/api/tests", parent: launcher.id, repo: "/work/api")
        let all = [launcher, first, second]
        XCTAssertEqual(scope(first, all), [first.id, second.id])
        XCTAssertEqual(scope(first, all, grouped: [launcher.id]), [first.id])
    }

    func testDistinctiveResourceAndRepeatedVisitsCanJoinUntitledRootsOnlyInCompatibleContexts() {
        let first = pane("/work/api", repo: "/work/api")
        var peer = pane("/work/api", repo: "/work/api")
        let all = [first, peer]
        let visits = [first.id, peer.id, first.id, peer.id, first.id]
        let resource: Set<String> = ["target:billing-preview"]
        var hints = [first.id: WorkspaceScope.Signals(resources: resource, lastInput: 100),
                     peer.id: WorkspaceScope.Signals(resources: resource, lastInput: 110)]
        XCTAssertEqual(scope(first, all, trail: visits, signals: hints), [first.id, peer.id])
        XCTAssertEqual(scope(first, all, trail: Array(visits.prefix(3)), signals: hints), [first.id])

        peer.repoRoot = "/work/ui"
        peer.cwd = "/work/ui"
        XCTAssertEqual(scope(first, [first, peer], trail: visits, signals: hints), [first.id])

        hints[first.id]?.task = "Migrate billing"
        hints[peer.id]?.task = "Remove previews"
        XCTAssertEqual(scope(first, all, trail: visits, signals: hints), [first.id])
    }

    func testIndependentKnownProjectsRequireStrongerIntentEvenWithMatchingTask() {
        let first = pane("/work/api", repo: "/work/api")
        let peer = pane("/work/ui", repo: "/work/ui")
        let visits = [first.id, peer.id, first.id, peer.id, first.id]
        let task = WorkspaceScope.Signals(task: "Remove legacy auth integration")
        let hints = [first.id: task, peer.id: task]
        XCTAssertEqual(scope(first, [first, peer], trail: visits, signals: hints), [first.id])

        var coordinated = task
        coordinated.resources = ["target:check-legacy-auth-integration"]
        XCTAssertEqual(scope(peer, [peer, first], trail: visits, signals: [first.id: coordinated, peer.id: coordinated]),
                       [first.id, peer.id])
    }

    func testFloatingLauncherDoesNotBecomeMemberOrSupplySiblingEvidence() {
        let launcher = pane("/work/api", repo: "/work/api", floating: true)
        let first = pane("/work/api", parent: launcher.id, repo: "/work/api")
        let second = pane("/work/api", parent: launcher.id, repo: "/work/api")
        let all = [launcher, first, second]
        XCTAssertEqual(scope(first, all), [first.id])
        XCTAssertEqual(scope(launcher, all, previous: [[first.id, launcher.id]]), [])
    }

    func testTypedResourceOnDifferentHostsDoesNotTieIndependentRoots() {
        let lead = pane("/work/dev", host: "host-a")
        let peer = pane("/work/dev", host: "host-b")
        let signals = [lead.id: WorkspaceScope.Signals(task: "Test billing", resources: ["port:3000"], lastInput: 100),
                       peer.id: WorkspaceScope.Signals(task: "Test billing", resources: ["port:3000"], lastInput: 110)]
        XCTAssertEqual(scope(lead, [lead, peer], trail: [lead.id, peer.id, lead.id], signals: signals), [lead.id])
    }
}
