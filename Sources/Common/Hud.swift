// HUD windows: floating panes locked to the screen, not the camera.
//
//   viewport (y up)
//   ┌────────────────────────────────┐
//   │                     ┌────────┐ │
//   │                     │  HUD   │ │  corner = .topRight
//   │                     └────────┘ │  dx, dy = inset from that corner
//   │                          ▲dy   │
//   └────────────────────────────────┘
//
// A placement anchors to a corner, so it holds when the window resizes.
// Pure geometry in view points: no AppKit, so it is tested without a canvas.

import Foundation

public enum HudCorner: String, Codable, Sendable, CaseIterable {
    case topLeft = "tl"
    case topRight = "tr"
    case bottomLeft = "bl"
    case bottomRight = "br"

    // "top-right", "tr", "topright": what a CLI or script says.
    public init?(name: String) {
        let key = name.lowercased().replacingOccurrences(of: "-", with: "")
        switch key {
        case "tl", "topleft": self = .topLeft
        case "tr", "topright": self = .topRight
        case "bl", "bottomleft": self = .bottomLeft
        case "br", "bottomright": self = .bottomRight
        default: return nil
        }
    }

    fileprivate var isLeft: Bool { self == .topLeft || self == .bottomLeft }
    fileprivate var isTop: Bool { self == .topLeft || self == .topRight }
}

public struct HudPlacement: Codable, Sendable, Equatable {
    public static let minW: Double = 160
    public static let minH: Double = 120
    // Gap kept from the window edge when a HUD is first docked.
    public static let defaultInset: Double = 16

    public var corner: HudCorner
    public var dx: Double
    public var dy: Double
    public var w: Double
    public var h: Double

    public init(corner: HudCorner, dx: Double = defaultInset, dy: Double = defaultInset,
                w: Double, h: Double) {
        self.corner = corner; self.dx = dx; self.dy = dy; self.w = w; self.h = h
    }

    // Where it sits in `viewport`, kept fully on screen: a window that
    // shrank below the HUD squeezes it instead of losing it off an edge.
    // `floor` is the smallest pane (CellMetrics.floor), HUDs included.
    public func resolve(in viewport: Rect, floor: Extent = Extent(w: minW, h: minH)) -> Rect {
        let width = min(max(w, floor.w), max(viewport.w, floor.w))
        let height = min(max(h, floor.h), max(viewport.h, floor.h))
        let x = corner.isLeft ? dx : viewport.w - dx - width
        let y = corner.isTop ? viewport.h - dy - height : dy

        return Rect(x: viewport.x + clamp(x, 0, viewport.w - width),
                    y: viewport.y + clamp(y, 0, viewport.h - height),
                    w: width, h: height)
    }

    // The placement that resolves to `rect`: anchored to the nearest corner.
    // Locking a pane at its current screen spot goes through this, so
    // nothing jumps.
    public static func from(_ rect: Rect, in viewport: Rect) -> HudPlacement {
        let left = rect.x + rect.w / 2 < viewport.x + viewport.w / 2
        let top = rect.y + rect.h / 2 >= viewport.y + viewport.h / 2
        let corner: HudCorner
        switch (left, top) {
        case (true, true): corner = .topLeft
        case (false, true): corner = .topRight
        case (true, false): corner = .bottomLeft
        case (false, false): corner = .bottomRight
        }

        let dx = left ? rect.x - viewport.x : viewport.x + viewport.w - rect.x - rect.w
        let dy = top ? viewport.y + viewport.h - rect.y - rect.h : rect.y - viewport.y
        return HudPlacement(corner: corner, dx: max(dx, 0), dy: max(dy, 0), w: rect.w, h: rect.h)
    }

    private func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        min(max(v, lo), max(lo, hi))
    }
}
