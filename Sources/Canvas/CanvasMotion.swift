// Every pane move or resize the user didn't drag is a glide: you see it
// travel instead of popping to its new spot.
//
//   gctd move, lua, arrange,          ┌─ meta.rect = target (layout reads it,
//   keyboard resize, shoves, joins ──►│   via worldFrame)
//                                     └─ frame eases there (PaneGlide), the
//                                        terminal reflows once on land
//
// Panes don't fly through each other: PaneRoutes plans who goes around, who
// waits and who makes room. A group flies as one block.
//
// Mouse drags stay 1:1 with the pointer; a press lands any glide first.
//
// Our own moves echo back from the daemon. A burst of them (key repeat)
// echoes late: the echo of step 3 arriving after step 5 was aimed must not
// pull the pane back, so local aims are remembered until echoed.

import AppKit
import Common

// Who asked for a glide: the canvas (and it tells the daemon), or the
// daemon (whose word is final).
enum GlideOrigin {
    case local
    case daemon
}

extension CanvasView {
    // Enough to cover a key-repeat burst's echoes in flight.
    private static let maxAims = 16
    // A busy flight plan may take this many plain glides, no more.
    private static let maxRouteLegs = 3.0
    // Past this, planning costs frames and nobody can follow it anyway.
    private static let maxRouted = 40

    func setupMotion() {
        glide.tween = { [weak self] rects in self?.tweenPanes(rects) }
    }

    // Glides each pane to its rect; terminals reflow on land. Off-screen
    // sessions jump: nobody watches, and their panes leave `panes` once
    // switched.
    func glidePanes(_ moves: [PaneRect], origin: GlideOrigin = .local) {
        var steps = [GlideStep]()
        for m in moves {
            guard let pane = panes[m.id], !pane.isZoomed else { continue }

            if origin == .local { noteAim(m) }
            guard NSRectOverlap.from(landingFrame(pane)) != m.rect else { continue }

            pane.aim(m.rect)
            steps.append(GlideStep(id: m.id, from: NSRectOverlap.from(pane.frame), to: m.rect))
        }
        guard !steps.isEmpty else { return }

        guard cur === viewedCanvas else {
            landPanes(steps.map { PaneRect(id: $0.id, rect: $0.to) })
            return
        }

        glide.run(routed(steps), duration: GCTConfig.current.cameraAnimDuration) { [weak self] rects in
            self?.landPanes(rects)
        }
    }

    // MARK: Routes

    // What flies as one: a pane, or a group going somewhere in one piece.
    private struct Convoy {
        var steps: [Int]
        var from: Rect
        var to: Rect
    }

    // Adds a track to every step that can have one. Panes already in the air
    // are planned again with the new ones, or the two plans would collide.
    // Resizes and floating panes keep the plain glide: floaters pass above.
    private func routed(_ steps: [GlideStep]) -> [GlideStep] {
        guard !GCTConfig.current.allowWindowOverlap,
              steps.contains(where: canRoute) else { return steps }

        let new = Set(steps.map(\.id))
        let all = steps + glide.flying.filter { !new.contains($0) }.compactMap { id in
            guard let pane = panes[id], let to = glide.target(of: id) else { return nil }
            let step = GlideStep(id: id, from: NSRectOverlap.from(pane.frame), to: to)
            return canRoute(step) ? step : nil
        }
        guard all.count <= Self.maxRouted else { return steps }

        let planned = plan(all)
        guard planned.contains(where: { canRoute($0) && $0.track == nil }) else { return planned }

        // Walled in, like the middle of an island: the neighbors scoot over
        // and come back. Not the one you're in, or holding.
        let neighbors = still(besides: Set(all.map(\.id))).filter { $0.id != focusedID && !isHeld($0.id) }
            .sorted { $0.id.description < $1.id.description }
            .map { GlideStep(id: $0.id, from: NSRectOverlap.from($0.frame), to: NSRectOverlap.from($0.frame)) }
        guard all.count + neighbors.count <= Self.maxRouted else { return planned }
        return plan(all + neighbors).filter { $0.from != $0.to || $0.track?.end ?? 0 > 0 }
    }

    private func plan(_ steps: [GlideStep]) -> [GlideStep] {
        var all = steps
        let convoys = convoys(all)
        let leg = GCTConfig.current.cameraAnimDuration
        let tracks = PaneRoutes.plan(convoys.map { .init(from: $0.from, to: $0.to) },
                                     around: routeWalls(moving: Set(all.map(\.id))),
                                     leg: leg, limit: leg * Self.maxRouteLegs)

        for (convoy, track) in zip(convoys, tracks) {
            for i in convoy.steps {
                let from = all[i].from
                all[i].track = track?.shifted(x: from.x - convoy.from.x, y: from.y - convoy.from.y)
            }
        }
        return all
    }

    private func canRoute(_ s: GlideStep) -> Bool {
        s.from.w == s.to.w && s.from.h == s.to.h && panes[s.id]?.meta.floating == false
    }

    private func convoys(_ steps: [GlideStep]) -> [Convoy] {
        let at = Dictionary(steps.indices.filter { canRoute(steps[$0]) }.map { (steps[$0].id, $0) },
                            uniquingKeysWith: { _, last in last })
        var out = [Convoy]()
        var grouped = Set<Int>()

        for (gid, meta) in groupMetas.sorted(by: { $0.key.description < $1.key.description }) {
            let live = meta.members.filter { panes[$0] != nil }
            let members = live.compactMap { at[$0] }
            guard !members.isEmpty, members.count == live.count, movesAsOne(members.map { steps[$0] }),
                  let from = GroupGeometry.bounds(frames: members.map { steps[$0].from }),
                  let to = GroupGeometry.bounds(frames: members.map { steps[$0].to }) else { continue }
            grouped.formUnion(members)
            out.append(Convoy(steps: members, from: from, to: to))
        }
        for i in at.values.sorted() where !grouped.contains(i) {
            out.append(Convoy(steps: [i], from: steps[i].from, to: steps[i].to))
        }
        return out
    }

    private func movesAsOne(_ steps: [GlideStep]) -> Bool {
        let slack = 0.5
        let (dx, dy) = (steps[0].to.x - steps[0].from.x, steps[0].to.y - steps[0].from.y)
        return steps.allSatisfy { abs($0.to.x - $0.from.x - dx) < slack && abs($0.to.y - $0.from.y - dy) < slack }
    }

    private func still(besides moving: Set<PaneID>) -> [PaneView] {
        panes.values.filter { !moving.contains($0.id) && !$0.meta.floating && !$0.isZoomed }
    }

    // Everything that holds still: tiled panes, and whole groups with their
    // frame. A group with members on the move is just its panes.
    private func routeWalls(moving: Set<PaneID>) -> [Rect] {
        let parked = groupMetas.values.filter { meta in !meta.members.contains(where: moving.contains) }
        return still(besides: moving).map { NSRectOverlap.from($0.frame) }
            + parked.compactMap { meta in
                GroupGeometry.bounds(frames: meta.members.compactMap { panes[$0].map { NSRectOverlap.from($0.frame) } })
            }
    }

    // Where a pane ends up: its glide target, else where it is.
    func landingFrame(_ pane: PaneView) -> NSRect {
        glide.target(of: pane.id).map(NSRectOverlap.to) ?? pane.frame
    }

    // A daemon rect for a pane we moved ourselves: true when it's an echo
    // of one of our aims, so it changes nothing. Older aims go with it.
    func isOwnEcho(_ m: PaneRect) -> Bool {
        guard var aims = cur.aims[m.id] else { return false }
        guard let i = aims.firstIndex(of: m.rect) else {
            // The daemon put it somewhere else: its word wins.
            cur.aims[m.id] = nil
            return false
        }

        aims.removeFirst(i + 1)
        cur.aims[m.id] = aims.isEmpty ? nil : aims
        return true
    }

    private func noteAim(_ m: PaneRect) {
        var aims = cur.aims[m.id] ?? []
        aims.append(m.rect)
        cur.aims[m.id] = Array(aims.suffix(Self.maxAims))
    }

    private func tweenPanes(_ rects: [PaneRect]) {
        for r in rects {
            panes[r.id]?.showFrame(NSRectOverlap.to(r.rect))
        }
        refreshGroupViews()
        refreshOcclusion()
    }

    private func landPanes(_ rects: [PaneRect]) {
        for r in rects {
            panes[r.id]?.setRect(NSRectOverlap.to(r.rect), notifySurface: true)
        }
        refreshGroupViews()
        refreshOcclusion()
    }
}
