// Every pane move or resize the user didn't drag is a glide: you see it
// travel instead of popping to its new spot.
//
//   gctd move, lua, arrange,          ┌─ meta.rect = target (layout reads it,
//   keyboard resize, shoves, joins ──►│   via worldFrame)
//                                     └─ frame eases there (PaneGlide), the
//                                        terminal reflows once on land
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

        glide.run(steps, duration: GCTConfig.current.cameraAnimDuration) { [weak self] rects in
            self?.landPanes(rects)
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
