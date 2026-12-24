// One trackpad gesture has one destination, including its momentum tail.
// A canvas pan can coast across terminals and HUDs without scrolling them.

import AppKit
import Common

struct ScrollGesture {
    enum Target: Equatable {
        case canvas
        case terminal(PaneID)
        case chrome
        case legacy
    }

    private var owner: Target?
    private var lifted = false

    mutating func cancel() {
        owner = nil
        lifted = false
    }

    mutating func target(phase: NSEvent.Phase, momentum: NSEvent.Phase,
                         pick: () -> Target) -> Target? {
        if !momentum.isEmpty {
            // Never start a gesture from stray momentum after a click.
            defer {
                if !momentum.intersection([.ended, .cancelled]).isEmpty { cancel() }
            }
            return owner
        }

        if phase.isEmpty {
            // Wheel ticks have no phases and hit-test independently.
            cancel()
            return pick()
        }
        if phase.contains(.cancelled) {
            cancel()
            return nil
        }

        // Some devices begin with .changed. A previous gesture that ended
        // without inertia must not own the next one.
        if owner == nil || lifted || !phase.intersection([.began, .mayBegin]).isEmpty {
            owner = pick()
        }
        lifted = phase.contains(.ended)
        return owner
    }
}

extension PaneView {
    func scrollTerminal(_ event: NSEvent, at point: CGPoint, legacy: Bool = false) {
        guard let host else { return }

        // Ghostty reports wheels at its cached cursor, which can still be
        // (-1,-1) after panning a terminal under a stationary pointer. Keep
        // the captured gesture inside its original surface as it coasts.
        let local = surfacePoint(at: point)
        let size = surfaceHostView.bounds.size
        host.mousePos(x: max(0, min(local.x, size.width - 1)),
                      y: max(0, min(local.y, size.height - 1)),
                      mods: GhosttyMods(event.modifierFlags))
        // AppKit supplies precise deltas in points. Ghostty accumulates them
        // in raster pixels against the current cell size. A fixed 2x factor
        // changes scroll speed across displays and camera re-rasterization.
        let m = event.hasPreciseScrollingDeltas && !legacy ? host.scale : 1.0
        host.mouseScroll(x: event.scrollingDeltaX * m, y: event.scrollingDeltaY * m,
                         mods: GhosttyScrollMods(event))
    }
}
