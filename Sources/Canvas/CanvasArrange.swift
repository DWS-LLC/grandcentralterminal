// Arrange By: one-shot tidy of panes, Finder "Clean Up By" style.
//
//   scope ──► units ──► sort ──► pack ──► nudge clear ──► place
//
//   scope   selection | one group's members | the whole canvas
//   units   a loose pane, or a whole group (rigid block)
//   pack    ArrangeEngine (Common): rows / columns / grid
//   place   local frames now + one atomic arrangePanes per daemon
//
// Relax is the same pipeline with springs for the pack step: related
// units pull together, strangers push apart (Common/Spring).
//
// Islands skips the units: IslandMap decides who belongs together and
// IslandLayout places everything, groups included as rigid blocks.
//
// Nothing here is live: the layout is solved once and panes stay free
// afterwards. Every run is undoable (ArrangeState.undo).

import AppKit
import Common

// Islands clusters by what belongs together; relation lays out the cable
// tree (Relax); sort packs by key and shape.
enum ArrangeMode {
    case islands, relation, sort

    static let islandsTitle = "Islands"
    static let relationTitle = "Relation"
}

enum ArrangeKey: String, CaseIterable {
    case position, name, directory, status, focus, activity

    var title: String {
        switch self {
        case .position: "Clean Up"
        case .name: "Name"
        case .directory: "Directory"
        case .status: "Status"
        case .focus: "Last Focused"
        case .activity: "Activity"
        }
    }
}

extension ArrangeShape {
    var title: String {
        switch self {
        case .rows: "Rows"
        case .columns: "Columns"
        case .grid: "Grid"
        }
    }
}

enum ArrangeScope {
    case auto            // resolved at fire time: selection > focused group > all
    case all
    case selection
    case group(GroupID)
}

// What a menu item asks for: change one axis, then arrange.
struct ArrangeAction {
    enum Change {
        case islands
        case relation
        case key(ArrangeKey)
        case shape(ArrangeShape)
    }
    var change: Change
    var scope: ArrangeScope
}

// One arrange run: where panes were, and where the run put them. Undo
// only trusts panes still sitting at `after`.
struct ArrangeUndo {
    var before: [PaneRect]
    var after: [PaneRect]
}

struct WorkspaceDecision {
    var focus: PaneID
    var members: Set<PaneID>
    var detail: String
}

// Per-canvas memory: last choices, undo stack, and the focus/output
// clocks the Last Focused / Activity keys sort on.
final class ArrangeState {
    private static let undoDepth = 10
    private static let focusTrailDepth = 32
    // Output within this long of a keystroke is echo, not work.
    private static let echoWindow: CFAbsoluteTime = 0.3
    // Coarser than any human-visible difference; spares the hot path.
    private static let outputResolution: CFAbsoluteTime = 1

    var mode: ArrangeMode = .islands
    var key: ArrangeKey = .name
    var shape: ArrangeShape = .rows
    var lastWorkspaceDecision: WorkspaceDecision?
    private(set) var undo = [ArrangeUndo]()

    private var focusClock: UInt64 = 0
    private var focusStamp = [PaneID: UInt64]()
    private(set) var workspaceFocusTrail = [PaneID]()
    private var lastOutput = [PaneID: CFAbsoluteTime]()
    private var compacted = [(members: Set<PaneID>, viewport: ArrangeSize, manual: Set<Int>, frames: [Rect])]()
    private(set) var inferredWorkspaces = [Set<PaneID>]()
    private var openedAt = [PaneID: CFAbsoluteTime]()
    private var lastInput = [PaneID: CFAbsoluteTime]()

    func noteFocus(_ id: PaneID, deliberate: Bool) {
        focusClock += 1
        focusStamp[id] = focusClock
        if deliberate, workspaceFocusTrail.last != id {
            workspaceFocusTrail.append(id)
            if workspaceFocusTrail.count > Self.focusTrailDepth { workspaceFocusTrail.removeFirst() }
        }
    }

    func noteOpen(_ id: PaneID) { openedAt[id] = CFAbsoluteTimeGetCurrent() }

    func workspaceActivity(_ id: PaneID, now: CFAbsoluteTime) -> (input: Double?, opened: Double?) {
        let input = lastInput[id].flatMap { now - $0 <= 300 ? $0 : nil }
        return (input, openedAt[id])
    }

    func rememberWorkspace(_ members: Set<PaneID>) {
        inferredWorkspaces.removeAll { !$0.isDisjoint(with: members) }
        inferredWorkspaces.append(members)
        if inferredWorkspaces.count > Self.undoDepth { inferredWorkspaces.removeFirst() }
    }

    func noteInput(_ id: PaneID) {
        lastInput[id] = CFAbsoluteTimeGetCurrent()
    }

    // Hot path: every live chunk lands here.
    func noteOutput(_ id: PaneID) {
        let now = CFAbsoluteTimeGetCurrent()
        if let typed = lastInput[id], now - typed < Self.echoWindow { return }
        if let last = lastOutput[id], now - last < Self.outputResolution { return }
        lastOutput[id] = now
    }

    func forget(_ id: PaneID) {
        focusStamp.removeValue(forKey: id)
        lastOutput.removeValue(forKey: id)
        lastInput.removeValue(forKey: id)
        openedAt.removeValue(forKey: id)
        for i in inferredWorkspaces.indices { inferredWorkspaces[i].remove(id) }
        inferredWorkspaces.removeAll { $0.count < 2 }
        compacted.removeAll { $0.members.contains(id) }
    }

    func compactedFrames(for members: Set<PaneID>, viewport: ArrangeSize, manual: Set<Int>) -> [Rect]? {
        compacted.first { $0.members == members && $0.viewport == viewport && $0.manual == manual }?.frames
    }

    func noteCompaction(_ frames: [Rect], for members: Set<PaneID>, viewport: ArrangeSize, manual: Set<Int>) {
        compacted.removeAll { $0.members == members }
        compacted.append((members, viewport, manual, frames))
        if compacted.count > Self.undoDepth { compacted.removeFirst() }
    }

    func focusRank(_ id: PaneID) -> Double { Double(focusStamp[id] ?? 0) }
    func outputRank(_ id: PaneID) -> Double { lastOutput[id] ?? 0 }

    func pushUndo(_ entry: ArrangeUndo) {
        undo.append(entry)
        if undo.count > Self.undoDepth { undo.removeFirst() }
    }

    func popUndo() -> ArrangeUndo? { undo.popLast() }
}

// A loose pane, or a group moving as one block (frame = its grown bounds).
private struct ArrangeUnit {
    var panes: [PaneID]
    var group: GroupID?
    var frame: Rect
}

extension CanvasView {
    // MARK: Entry points

    // False when refused (beeps); true when it ran, even if nothing moved.
    @discardableResult
    func arrangeCanvas(scope: ArrangeScope) -> Bool {
        // Neither is a sort: islands cluster, relation is the cable tree.
        switch arrange.mode {
        case .islands: return islandCanvas(scope: scope)
        case .relation: return relaxCanvas(scope: scope)
        case .sort: break
        }

        // A zoomed pane's frame is local-only until unzoom.
        guard zoomSavedPane == nil else { NSSound.beep(); return false }

        let rects = paneRects()
        let resolved = resolveArrangeScope(scope)
        let units = arrangeUnits(resolved, rects: rects)
        guard units.count >= 2 else { NSSound.beep(); return false }

        let ordered = sortedUnits(units, by: arrange.key)
        let moves = solveArrange(ordered, scope: resolved, rects: rects)
        commitArrange(moves, from: rects)
        return true
    }

    // All or nothing: a pane moved, closed, or a newcomer sitting in an
    // old spot makes the snapshot stale, and a stale restore would stack
    // panes on each other.
    func undoArrange() {
        guard let entry = arrange.popUndo(), undoIsFresh(entry) else { NSSound.beep(); return }
        placePanes(entry.before)
    }

    private func undoIsFresh(_ entry: ArrangeUndo) -> Bool {
        let rects = paneRects()
        let touched = Set(entry.after.map(\.id))

        for m in entry.after where rects[m.id] != m.rect { return false }

        let others = rects.filter { !touched.contains($0.key) }.map(\.value)
        for m in entry.before {
            if others.contains(where: { Overlap.overlaps(m.rect, $0) }) { return false }
        }
        return true
    }

    func resolveArrangeScope(_ scope: ArrangeScope) -> ArrangeScope {
        guard case .auto = scope else { return scope }
        if !liveSelected().isEmpty { return .selection }
        if let f = focusedID, let g = groupOf(f) { return .group(g) }
        return .all
    }

    // MARK: Units

    private func arrangeUnits(_ scope: ArrangeScope, rects: [PaneID: Rect]) -> [ArrangeUnit] {
        switch scope {
        case .group(let gid):
            let members = groupMetas[gid]?.members ?? []
            return members.compactMap { id in
                rects[id].map { ArrangeUnit(panes: [id], group: nil, frame: $0) }
            }
        case .selection:
            return blockUnits(Set(liveSelected()), rects: rects)
        case .all, .auto:
            return blockUnits(Set(rects.keys), rects: rects)
        }
    }

    // Groups fully inside `ids` move as one block, loose panes alone. A
    // group only partly inside stays put: moving some members would tear it.
    private func blockUnits(_ ids: Set<PaneID>, rects: [PaneID: Rect]) -> [ArrangeUnit] {
        var out = [ArrangeUnit]()
        var grouped = Set<PaneID>()

        for (gid, meta) in groupMetas {
            let live = meta.members.filter { rects[$0] != nil }
            grouped.formUnion(live)
            guard !live.isEmpty, live.allSatisfy(ids.contains),
                  let bounds = GroupGeometry.bounds(frames: live.compactMap { rects[$0] })
            else { continue }
            out.append(ArrangeUnit(panes: live, group: gid, frame: bounds))
        }

        for id in ids where !grouped.contains(id) {
            guard let r = rects[id] else { continue }
            out.append(ArrangeUnit(panes: [id], group: nil, frame: r))
        }
        return out
    }

    // MARK: Order

    // Top-to-bottom rows (a row = tops within half a pane height), left to
    // right inside each. The base order every key falls back on.
    // A row = tops within this fraction of the first unit's height.
    private static let rowTolerance = 0.5

    private func readingOrder(_ units: [ArrangeUnit]) -> [ArrangeUnit] {
        let byTop = units.sorted { ($0.frame.y + $0.frame.h) > ($1.frame.y + $1.frame.h) }
        var rows = [[ArrangeUnit]]()
        for u in byTop {
            let top = u.frame.y + u.frame.h
            if let first = rows.last?.first,
               first.frame.y + first.frame.h - top <= first.frame.h * Self.rowTolerance {
                rows[rows.count - 1].append(u)
                continue
            }
            rows.append([u])
        }
        return rows.flatMap { $0.sorted { $0.frame.x < $1.frame.x } }
    }

    private func sortedUnits(_ units: [ArrangeUnit], by key: ArrangeKey) -> [ArrangeUnit] {
        let base = readingOrder(units)
        guard key != .position else { return base }

        let ranked = base.enumerated().map { (idx: $0.offset, unit: $0.element, rank: rank($0.element, key)) }
        let sorted = ranked.sorted { a, b in
            let order = a.rank.text.localizedStandardCompare(b.rank.text)
            if order != .orderedSame { return order == .orderedAscending }
            if a.rank.num != b.rank.num { return a.rank.num < b.rank.num }
            return a.idx < b.idx
        }
        return sorted.map(\.unit)
    }

    // Text keys sort ascending; numeric keys are negated so the biggest
    // (most recent, most urgent) comes first.
    private func rank(_ u: ArrangeUnit, _ key: ArrangeKey) -> (text: String, num: Double) {
        let first = u.panes.first.flatMap { panes[$0] }
        switch key {
        case .position:
            return ("", 0)
        case .name:
            if let g = u.group, let name = groupMetas[g]?.name { return (name, 0) }
            return (first.map(arrangeLabel) ?? "", 0)
        case .directory:
            let host = first?.meta.host ?? LocalHost
            return (host + (first?.meta.cwd ?? ""), 0)
        case .status:
            let best = u.panes.map { statusPriority(panes[$0]?.programStatus?.state) }.min() ?? 0
            return ("", Double(best))
        case .focus:
            return ("", -(u.panes.map(arrange.focusRank).max() ?? 0))
        case .activity:
            return ("", -(u.panes.map(arrange.outputRank).max() ?? 0))
        }
    }

    private func arrangeLabel(_ pane: PaneView) -> String {
        pane.displayName
    }

    // Needs-attention first; panes that report nothing last.
    private static let statusOrder: [ProgramState?] = [.blocked, .error, .working, .done, .idle, nil]

    private func statusPriority(_ state: ProgramState?) -> Int {
        Self.statusOrder.firstIndex(of: state) ?? Self.statusOrder.count
    }

    // MARK: Solve

    // Pack, anchor at the old bounds' top-left, nudge the whole result
    // clear of everything that isn't moving, then fan units back out to
    // per-pane rects. Only panes whose rect changed come back.
    private func solveArrange(_ units: [ArrangeUnit], scope: ArrangeScope,
                              rects: [PaneID: Rect]) -> [PaneRect] {
        guard let old = ArrangeEngine.bounds(units.map(\.frame)) else { return [] }

        var sizes = units.map { ArrangeSize(w: $0.frame.w, h: $0.frame.h) }
        if arrange.shape == .grid {
            normalize(&sizes, units: units)
        }

        let limit = arrangeLimit(sizes, old: old, scope: scope)
        let gap = Double(GCTConfig.current.windowGap)
        let layout = ArrangeEngine.pack(sizes, shape: arrange.shape, limit: limit, gap: gap)

        // Layout space is y-down from the old top-left; the canvas is y-up.
        let top = old.y + old.h
        let frames = layout.map { Rect(x: old.x + $0.x, y: top - $0.y - $0.h, w: $0.w, h: $0.h) }
        let placed = clearance(of: frames, scope: scope, moving: Set(units.flatMap(\.panes)),
                               rects: rects, gap: gap)

        return fanOut(units, placed, rects: rects)
    }

    // Unit frames back to per-pane rects; a group block shifts its members
    // rigidly. Only panes whose rect changed come back.
    private func fanOut(_ units: [ArrangeUnit], _ placed: [Rect],
                        rects: [PaneID: Rect]) -> [PaneRect] {
        var out = [PaneRect]()
        for (u, f) in zip(units, placed) {
            let dx = f.x - u.frame.x
            let dy = f.y - u.frame.y
            for id in u.panes {
                guard let r = rects[id] else { continue }
                let target = u.group == nil
                    ? f
                    : Rect(x: r.x + dx, y: r.y + dy, w: r.w, h: r.h)
                if target != r { out.append(PaneRect(id: id, rect: target)) }
            }
        }
        return out
    }

    // Grid cells are uniform: loose panes snap to the median size, group
    // blocks keep theirs (a block is a layout, not a cell).
    private func normalize(_ sizes: inout [ArrangeSize], units: [ArrangeUnit]) {
        let loose = units.indices.filter { units[$0].group == nil }
        guard let med = ArrangeEngine.median(loose.map { sizes[$0] }) else { return }
        for i in loose { sizes[i] = med }
    }

    // Rows wrap at the visible width (one group: its own width), never
    // narrower than the widest unit.
    private func arrangeLimit(_ sizes: [ArrangeSize], old: Rect, scope: ArrangeScope) -> ArrangeSize {
        var limit = ArrangeSize(w: Double(camera.screenToWorldDistance(bounds.width)),
                                h: Double(camera.screenToWorldDistance(bounds.height)))
        if case .group = scope {
            limit = ArrangeSize(w: old.w, h: old.h)
        }
        limit.w = max(limit.w, sizes.map(\.w).max() ?? 0)
        limit.h = max(limit.h, sizes.map(\.h).max() ?? 0)
        return limit
    }

    // Frames moved clear of panes and groups staying put. Floating panes
    // are allowed to overlap, so they never block.
    //
    //   group scope   one rigid shift of the grown group bounds: the
    //                 members must stay a layout, and the frame the
    //                 neighbours see is the padded one, not the raw panes
    //   otherwise     each unit dodges on its own, so one stray pane in
    //                 the middle doesn't shove the whole arrangement
    private func clearance(of frames: [Rect], scope: ArrangeScope, moving: Set<PaneID>,
                           rects: [PaneID: Rect], gap: Double) -> [Rect] {
        var obstacles = staying(moving: moving, rects: rects)

        if case .group = scope {
            guard let grown = GroupGeometry.bounds(frames: frames) else { return frames }
            let clean = Overlap.resolve(grown, obstacles: obstacles, gap: gap)
            let dx = clean.x - grown.x, dy = clean.y - grown.y
            return frames.map { Rect(x: $0.x + dx, y: $0.y + dy, w: $0.w, h: $0.h) }
        }

        var out = [Rect]()
        for f in frames {
            let clean = Overlap.resolve(f, obstacles: obstacles, gap: gap)
            out.append(clean)
            obstacles.append(clean)
        }
        return out
    }

    // Panes and group bounds that stay put while `moving` is rearranged.
    private func staying(moving: Set<PaneID>, rects: [PaneID: Rect]) -> [Rect] {
        let floating = floatingPanes()
        var out = rects.filter { !moving.contains($0.key) && !floating.contains($0.key) }
            .map(\.value)
        for (gid, b) in GroupLayout.bounds(groups: groupMetas, panes: rects) {
            let members = groupMetas[gid]?.members ?? []
            if members.contains(where: { !moving.contains($0) }) { out.append(b) }
        }
        return out
    }

    // MARK: Islands

    static let arrangeIslandsTitle = "Arrange Islands"

    // ⌘⇧A: the selection if there is one, else everything. A focused group
    // doesn't narrow it; the menu does that.
    func arrangeIslands() {
        islandCanvas(scope: liveSelected().isEmpty ? .all : .selection)
    }

    // False when refused (beeps). Drags don't pin a pane here: you asked for
    // a tidy canvas, and Undo Arrange has the old one.
    @discardableResult
    private func islandCanvas(scope: ArrangeScope) -> Bool {
        guard zoomSavedPane == nil else { NSSound.beep(); return false }

        let rects = paneRects()
        let resolved = resolveArrangeScope(scope)
        let items = islandPanes(resolved, rects: rects)
        guard items.count >= 2 else { NSSound.beep(); return false }

        let chart = IslandMap.chart(items, focusTrail: arrange.workspaceFocusTrail)
        let gap = Double(GCTConfig.current.windowGap)
        let moving = Set(items.map(\.meta.id))
        let viewport = ArrangeSize(w: fitViewport.width, h: fitViewport.height)

        // Inside a group, the whole result dodges as one: it stays a group.
        var obstacles = staying(moving: moving, rects: rects)
        if case .group = resolved { obstacles = [] }

        var frames = IslandLayout.place(chart, panes: items, anchor: items.firstIndex { $0.meta.id == focusedID },
                                        obstacles: obstacles, viewport: viewport, gap: gap)
        if case .group = resolved {
            frames = clearance(of: frames, scope: resolved, moving: moving, rects: rects, gap: gap)
        }

        let moves = zip(items, frames).filter { $0.meta.rect != $1 }.map { PaneRect(id: $0.meta.id, rect: $1) }
        arrange.lastWorkspaceDecision = islandDecision(chart, items, moved: moves.count)
        commitArrange(moves, from: rects)
        return true
    }

    // Floating panes stay where they float.
    private func islandPanes(_ scope: ArrangeScope, rects: [PaneID: Rect]) -> [IslandPane] {
        let now = CFAbsoluteTimeGetCurrent()
        let floating = floatingPanes()
        return arrangeUnits(scope, rects: rects).flatMap { unit in
            unit.panes.compactMap { id -> IslandPane? in
                guard let pane = panes[id], let rect = rects[id],
                      unit.group != nil || !floating.contains(id) else { return nil }
                var meta = pane.meta
                meta.rect = rect
                meta.name = pane.displayName
                return IslandPane(meta, signals: workspaceSignals(pane, now: now), group: unit.group)
            }
        }.sorted { $0.meta.id.description < $1.meta.id.description }
    }

    private func workspaceSignals(_ pane: PaneView, now: CFAbsoluteTime) -> WorkspaceScope.Signals {
        let activity = arrange.workspaceActivity(pane.id, now: now)
        return .init(task: programStatus.workspaceTitle(for: pane.id),
                     resources: pane.host?.workspaceResources() ?? [], lastInput: activity.input,
                     manuallyPlaced: pane.meta.manuallyPlaced, openedAt: activity.opened)
    }

    // What Explain Workspace shows: every island, and why strays joined.
    private func islandDecision(_ chart: IslandChart, _ items: [IslandPane], moved: Int) -> WorkspaceDecision? {
        guard let focus = focusedID else { return nil }

        var lines = ["\(chart.islands.count) islands. Moved \(moved) of \(items.count) panes."]
        for island in chart.islands {
            lines += ["", island.name.uppercased()]
            for pane in island.panes {
                let name = items[pane].meta.name ?? items[pane].meta.id.description
                lines.append("• " + name + (island.adopted[pane].map { ": \($0)" } ?? ""))
            }
        }
        return WorkspaceDecision(focus: focus, members: Set(items.map(\.meta.id)),
                                 detail: lines.joined(separator: "\n"))
    }

    // MARK: Compact Workspace

    static let compactWorkspaceTitle = "Compact Workspace"

    func canCompactWorkspace() -> Bool {
        zoomSavedPane == nil && hud.focusedID == nil && focusedID != nil && panes.count > 1
    }

    func compactWorkspace() {
        guard let scope = focusedWorkspace() else { NSSound.beep(); return }
        let (focus, group, members, _) = scope
        var placement = "No other panes qualified for this workspace."
        defer {
            arrange.lastWorkspaceDecision = workspaceDecision(scope, placement: placement)
        }
        guard members.count > 1 else { NSSound.beep(); return }
        if group == nil { arrange.rememberWorkspace(members) }
        let rects = paneRects()
        let units = members.sorted { $0.description < $1.description }.compactMap { id in
            rects[id].map { ArrangeUnit(panes: [id], group: nil, frame: $0) }
        }
        guard let anchor = units.firstIndex(where: { $0.panes[0] == focus }) else { return }
        let parents = unitParents(units)
        // Prefer the first root in explicit group order, otherwise a root
        // in stable ID order. Neither focus nor dragging elects a new lead.
        let lead = group.flatMap { groupMetas[$0] }?.members.lazy.compactMap { id in
            units.firstIndex { $0.panes[0] == id }
        }.first { parents[$0] == nil } ?? parents.firstIndex { $0 == nil } ?? units.startIndex
        let size = fitViewport.size
        let viewport = ArrangeSize(w: size.width, h: size.height)
        let manual = Set(units.indices.filter { panes[units[$0].panes[0]]?.meta.manuallyPlaced == true })
        let previous = arrange.compactedFrames(for: members, viewport: viewport, manual: manual)
        guard let packed = WorkspaceLayout.place(
            units.map(\.frame), anchor: anchor, lead: lead, parents: parents,
            obstacles: staying(moving: members, rects: rects), grouped: group != nil,
            viewport: viewport, gap: Double(GCTConfig.current.windowGap), previous: previous, manual: manual) else {
            placement = "No collision-free arrangement was found with the fixed panes."
            NSSound.beep(); return
        }
        let moves = fanOut(units, packed, rects: rects)
        placement = moves.isEmpty ? "No panes moved." : "Moved \(moves.count) of \(members.count) panes."
        if !moves.isEmpty || previous == nil {
            arrange.noteCompaction(packed, for: members, viewport: viewport, manual: manual)
        }
        commitArrange(moves, from: rects)
    }

    private typealias WorkspaceSelection = (focus: PaneID, group: GroupID?, members: Set<PaneID>,
                                             explanation: WorkspaceScope.Explanation?)

    private func focusedWorkspace() -> WorkspaceSelection? {
        guard zoomSavedPane == nil, hud.focusedID == nil,
              let focus = focusedID, panes[focus] != nil else { return nil }
        if let group = groupOf(focus), let meta = groupMetas[group] {
            return (focus, group, Set(meta.members.filter { panes[$0] != nil }), nil)
        }
        guard panes[focus]?.meta.floating == false else { return nil }
        let grouped = Set(groupMetas.values.flatMap(\.members))
        let now = CFAbsoluteTimeGetCurrent()
        var meta = [PaneID: PaneMeta]()
        var signals = [PaneID: WorkspaceScope.Signals]()
        for (id, pane) in panes {
            var value = pane.meta
            value.rect = NSRectOverlap.from(worldFrame(pane))
            meta[id] = value
            guard !value.floating, !grouped.contains(id) else { continue }
            signals[id] = workspaceSignals(pane, now: now)
        }
        let explanation = WorkspaceScope.explain(from: focus, panes: meta, excluding: grouped,
                                                 focusTrail: arrange.workspaceFocusTrail, signals: signals,
                                                 previous: arrange.inferredWorkspaces)
        return (focus, nil, explanation.members, explanation)
    }

    func explainWorkspace() {
        guard let window, window.attachedSheet == nil, let focus = focusedID else { return }
        let last = arrange.lastWorkspaceDecision
        let decision: WorkspaceDecision
        let when: String
        if let last, last.focus == focus || last.members.contains(focus) {
            decision = last
            when = "Last arrange"
        } else if let scope = focusedWorkspace() {
            decision = workspaceDecision(scope, placement: "Preview only. No panes moved.")
            when = "Current inference"
        } else {
            NSSound.beep(); return
        }

        let alert = NSAlert()
        alert.messageText = "Explain Workspace"
        alert.informativeText = "\(when) · \(panes[decision.focus]?.displayName ?? "Closed pane")"
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Copy Report")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 540, height: 320))
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        text.isEditable = false
        text.isSelectable = true
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainerInset = NSSize(width: 10, height: 8)
        text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        text.string = decision.detail
        scroll.documentView = text
        alert.accessoryView = scroll
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(decision.detail, forType: .string)
        }
    }

    private func workspaceDecision(_ scope: WorkspaceSelection, placement: String) -> WorkspaceDecision {
        let (focus, group, members, explanation) = scope
        func name(_ id: PaneID) -> String { panes[id]?.displayName ?? id.description }
        func ordered<S: Sequence>(_ ids: S) -> [PaneID] where S.Element == PaneID {
            ids.sorted { (name($0), $0.description) < (name($1), $1.description) }
        }
        let source = group.map { "Explicit group: \(groupMetas[$0]?.name ?? "Untitled"). Inference was not used." }
            ?? "Inferred workspace. Proximity only adds one ranking point to an eligible link. A deliberately parked, distant pane can veto a weak link."
        var lines = [source, placement, "", "IN WORKSPACE"]
        for id in ordered(members) {
            let notes = [id == focus ? "focused" : nil,
                         panes[id]?.meta.manuallyPlaced == true ? "position kept" : nil].compactMap { $0 }
            lines.append(notes.isEmpty ? "• \(name(id))" : "• \(name(id)) (\(notes.joined(separator: ", ")))")
        }
        if let links = explanation?.links, !links.isEmpty {
            lines += ["", "ACCEPTED LINKS"]
            for link in links {
                lines.append("• \(name(link.a)) ↔ \(name(link.b)): \(link.signals.joined(separator: ", "))")
            }
        }
        let others = ordered(panes.keys.filter { !members.contains($0) })
        if !others.isEmpty {
            lines += ["", "OUTSIDE WORKSPACE"]
            for id in others {
                let why = explanation?.excluded[id] ?? (group != nil ? "not in the explicit group" : "no qualifying link")
                lines.append("• \(name(id)): \(why)")
            }
        }
        return WorkspaceDecision(focus: focus, members: members, detail: lines.joined(separator: "\n"))
    }

    // MARK: Relax

    // A left-to-right tree of the cables instead of a pack: a pane sits right
    // of the pane that spawned it, siblings stack in order (top to bottom,
    // left to right, id as the last word), so the same canvas always
    // relaxes the same way. False when refused (beeps).
    @discardableResult
    func relaxCanvas(scope: ArrangeScope) -> Bool {
        guard zoomSavedPane == nil else { NSSound.beep(); return false }

        let rects = paneRects()
        let resolved = resolveArrangeScope(scope)
        let units = arrangeUnits(resolved, rects: rects).sorted(by: Self.stableOrder)
        guard units.count >= 2 else { NSSound.beep(); return false }

        let moves = solveRelax(units, scope: resolved, rects: rects)
        commitArrange(moves, from: rects)
        return true
    }

    private static func stableOrder(_ a: ArrangeUnit, _ b: ArrangeUnit) -> Bool {
        let (ta, tb) = (a.frame.y + a.frame.h, b.frame.y + b.frame.h)
        if ta != tb { return ta > tb }
        if a.frame.x != b.frame.x { return a.frame.x < b.frame.x }
        return (a.panes.first?.description ?? "") < (b.panes.first?.description ?? "")
    }

    private func solveRelax(_ units: [ArrangeUnit], scope: ArrangeScope,
                            rects: [PaneID: Rect]) -> [PaneRect] {
        let parents = unitParents(units)
        let moving = Set(units.flatMap(\.panes))
        let gap = Double(GCTConfig.current.windowGap)
        let solved = TreeLayout.place(units.map(\.frame), parents: parents,
                                      gap: gap)
        let anchored = anchorFocused(solved, units: units)
        let placed = clearance(of: anchored, scope: scope, moving: moving, rects: rects, gap: gap)
        return fanOut(units, placed, rects: rects)
    }

    // One rigid shift of the whole layout so the focused unit stays put:
    // the camera and the pane you're looking at hold still, the rest
    // moves around them. Nothing shifts when focus is outside the scope.
    private func anchorFocused(_ frames: [Rect], units: [ArrangeUnit]) -> [Rect] {
        guard let focus = focusedID,
              let i = units.firstIndex(where: { $0.panes.contains(focus) }) else { return frames }

        let dx = units[i].frame.x - frames[i].x
        let dy = units[i].frame.y - frames[i].y
        return frames.map { Rect(x: $0.x + dx, y: $0.y + dy, w: $0.w, h: $0.h) }
    }

    // The unit holding the pane that spawned any pane of the unit (the
    // first such unit if several). Nil for a unit nothing in scope spawned.
    private func unitParents(_ units: [ArrangeUnit]) -> [Int?] {
        var unitOf = [PaneID: Int]()
        for (i, u) in units.enumerated() {
            for id in u.panes { unitOf[id] = i }
        }

        return units.enumerated().map { i, u in
            u.panes.compactMap { panes[$0]?.meta.parent.flatMap { unitOf[$0] } }
                .filter { $0 != i }.min()
        }
    }

    // MARK: Place

    private func commitArrange(_ moves: [PaneRect], from rects: [PaneID: Rect]) {
        guard !moves.isEmpty else { return }
        let before = moves.compactMap { m in rects[m.id].map { PaneRect(id: m.id, rect: $0) } }
        arrange.pushUndo(ArrangeUndo(before: before, after: moves))
        placePanes(moves)
    }

    // Glides there; the daemon hears it now, so its echoes match.
    private func placePanes(_ moves: [PaneRect]) {
        let live = moves.filter { panes[$0.id] != nil }
        glidePanes(live)
        hub.arrangePanes(live)
    }
}
