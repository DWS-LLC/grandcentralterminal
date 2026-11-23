// Free space for camera fits: the biggest rect of the viewport that things
// sitting on top of it (a PiP window, HUDs) leave free.
//
//   ┌──────┬───────────────────┐       ┌──────┬───────────────────┐
//   │ HUD  │                   │       │ HUD  │                   │
//   ├──────┤   fit to the      │  ──►  ├──────┤   fits in here    │
//   │ HUD  │   whole view      │       │ HUD  │                   │
//   ├──────┴───────────────────┤       ├──────┴───────────────────┤
//   │ HUD                      │       │ HUD                      │
//   └──────────────────────────┘       └──────────────────────────┘
//
// Each obstacle cuts the area into the strips left, right, below and above
// it; every strip is cut again by the next obstacle. Of the rects left, the
// winner is the one `content` fits in at the largest zoom. Pure geometry in
// view points: no AppKit, so it is tested without a canvas.

import Foundation

public enum FreeSpace {
    // A free rect thinner than this share of the viewport is worse than
    // being covered: a fit would zoom to a postage stamp.
    public static let minShare = 0.3
    // Every obstacle multiplies the strips tried by four; more than this
    // many on screen is not a layout anyone made on purpose.
    private static let maxObstacles = 8

    // `viewport` minus what `obstacles` cover, as one rect. The viewport
    // itself when nothing touches it, or when the free part is a sliver.
    public static func rect(in viewport: Rect, avoiding obstacles: [Rect],
                            for content: Extent) -> Rect {
        let hits = obstacles.filter { overlaps($0, viewport) }.prefix(maxObstacles)
        guard !hits.isEmpty,
              let free = best(viewport, Array(hits), content),
              free.w >= viewport.w * minShare,
              free.h >= viewport.h * minShare else { return viewport }

        return free
    }

    private static func best(_ area: Rect, _ obstacles: [Rect], _ content: Extent) -> Rect? {
        guard let hit = obstacles.first(where: { overlaps($0, area) }) else { return area }

        let rest = obstacles.filter { $0 != hit }
        return strips(of: area, around: hit)
            .compactMap { best($0, rest, content) }
            .max { zoom($0, content) < zoom($1, content) }
    }

    // What is left of `area` left, right, below and above `hit`.
    private static func strips(of area: Rect, around hit: Rect) -> [Rect] {
        let areaMaxX = area.x + area.w, areaMaxY = area.y + area.h
        let hitMaxX = hit.x + hit.w, hitMaxY = hit.y + hit.h

        return [
            Rect(x: area.x, y: area.y, w: hit.x - area.x, h: area.h),
            Rect(x: hitMaxX, y: area.y, w: areaMaxX - hitMaxX, h: area.h),
            Rect(x: area.x, y: area.y, w: area.w, h: hit.y - area.y),
            Rect(x: area.x, y: hitMaxY, w: area.w, h: areaMaxY - hitMaxY),
        ].filter { $0.w > 0 && $0.h > 0 }
    }

    // Zoom at which `content` just fills `strip`.
    private static func zoom(_ strip: Rect, _ content: Extent) -> Double {
        min(strip.w / max(content.w, 1), strip.h / max(content.h, 1))
    }

    // Touching edges don't overlap.
    private static func overlaps(_ a: Rect, _ b: Rect) -> Bool {
        a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h
    }
}
