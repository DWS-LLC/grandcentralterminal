// Where islands go. The same column pack at two scales, then islands settle
// around the one you're in.
//
//   family   lead top-left, live panes next, dead ones last
//   island   families side by side, a wider gap between them
//   canvas   islands keep their rough direction from the focused one,
//            related ones end up next to each other, widest gap
//
// The focused pane never moves. Order inside a block comes from where panes
// are now (left to right, then down), which is also how columns fill, so
// running it twice changes nothing.

import Foundation

public enum IslandLayout {
    // Gaps scale with the panes: 8pt between 1500pt panes is invisible.
    private static let familyGapRatio = 0.06
    private static let islandGapRatio = 0.3

    // Placement cost: 1.0 of fit = the area of all islands, perfectly packed.
    private static let driftWeight = 0.35
    private static let bondWeight = 0.5
    // Islands already clear of each other stay unless a repack is this much
    // tighter. When their insides are tidy too, it takes a lot more: that's a
    // canvas we arranged, or an island you moved.
    private static let messySlack = 1.3
    private static let tidySlack = 2.5
    // Closer than this is float noise, not a move.
    private static let stillness = 0.5

    /// New frames, in the order of `panes`. `anchor` is the pane that stays put.
    public static func place(_ chart: IslandChart, panes: [IslandPane], anchor: Int?, obstacles: [Rect] = [],
                             viewport: ArrangeSize, gap: Double) -> [Rect] {
        let rects = panes.map(\.meta.rect)
        guard let typical = ArrangeEngine.median(rects.map { ArrangeSize(w: $0.w, h: $0.h) })?.h else { return rects }

        let packer = Packer(panes: panes, viewport: viewport, paneGap: gap.rounded(.up),
                            familyGap: max(gap, typical * familyGapRatio).rounded(.up))
        let islandGap = max(gap * 2, typical * islandGapRatio).rounded(.up)
        let blocks = chart.islands.map { packer.island($0) }
        let sea = Sea(blocks: blocks, bonds: chart.bonds, rects: rects, anchor: anchor,
                      obstacles: obstacles, viewport: viewport, gap: islandGap)

        var out = rects
        for (block, spot) in zip(blocks, sea.settle()) {
            for (i, at) in block.panes {
                let r = slot(at, in: spot)
                if !isStill(rects[i], r) { out[i] = r }
            }
        }
        return out
    }

    // MARK: Pack

    // Panes in their own space: origin top-left, y down.
    private struct Block {
        var panes: [Int: Rect]
        var size: ArrangeSize
        var lead: Int
    }

    private struct Packer {
        let panes: [IslandPane]
        let viewport: ArrangeSize
        let paneGap: Double
        let familyGap: Double

        func island(_ island: Island) -> Block {
            let families = island.families.map { units in
                family(lead: unit(units[0]), rest: units.dropFirst().map(unit))
            }
            return columns(reading(families), gap: familyGap)
        }

        private func family(lead: Block, rest: [Block]) -> Block {
            let dead = rest.filter { panes[$0.lead].meta.exited }
            let live = rest.filter { !panes[$0.lead].meta.exited }
            return columns([lead] + reading(live) + reading(dead), gap: paneGap)
        }

        // Whole-point sizes keep every offset whole, so order survives a rerun.
        private func unit(_ members: Island.Unit) -> Block {
            let frames = members.map { panes[$0].meta.rect }
            guard members.count > 1 || panes[members[0]].group != nil,
                  let bounds = GroupGeometry.bounds(frames: frames) else {
                let r = frames[0]
                return Block(panes: [members[0]: Rect(x: 0, y: 0, w: r.w, h: r.h)],
                             size: ArrangeSize(w: r.w.rounded(.up), h: r.h.rounded(.up)), lead: members[0])
            }

            let inside = zip(members, frames).map { i, r in
                (i, Rect(x: r.x - bounds.x, y: bounds.y + bounds.h - r.y - r.h, w: r.w, h: r.h))
            }
            return Block(panes: Dictionary(uniqueKeysWithValues: inside),
                         size: ArrangeSize(w: bounds.w.rounded(.up), h: bounds.h.rounded(.up)), lead: members[0])
        }

        // Left to right, then top to bottom: the order columns fill in.
        private func reading(_ blocks: [Block]) -> [Block] {
            guard let origin = blocks.first.map(corner) else { return [] }
            func key(_ b: Block) -> (Double, Double, Int) {
                let at = corner(b)
                return ((at.x - origin.x).rounded(), (origin.top - at.top).rounded(), b.lead)
            }
            return blocks.sorted { key($0) < key($1) }
        }

        // Where a block's top-left is on the canvas now, going by its lead.
        private func corner(_ b: Block) -> (x: Double, top: Double) {
            let r = panes[b.lead].meta.rect
            let inset = b.panes[b.lead]!
            return (r.x - inset.x, r.y + r.h + inset.y)
        }

        // Columns at whichever height best fits the screen's shape.
        private func columns(_ blocks: [Block], gap: Double) -> Block {
            let sizes = blocks.map(\.size)
            var best: (frames: [Rect], bounds: Rect, fit: Double)?
            for height in heights(sizes, gap: gap) {
                let limit = ArrangeSize(w: viewport.w, h: height)
                let frames = ArrangeEngine.pack(sizes, shape: .columns, limit: limit, gap: gap)
                guard let bounds = ArrangeEngine.bounds(frames) else { continue }
                let fit = IslandLayout.fit(bounds, viewport)
                if let best, (best.fit, best.bounds.w * best.bounds.h) <= (fit, bounds.w * bounds.h) { continue }
                best = (frames, bounds, fit)
            }
            guard let best else { return blocks[0] }

            var out = [Int: Rect]()
            for (block, at) in zip(blocks, best.frames) {
                for (i, r) in block.panes { out[i] = Rect(x: at.x + r.x, y: at.y + r.y, w: r.w, h: r.h) }
            }
            return Block(panes: out, size: ArrangeSize(w: best.bounds.w, h: best.bounds.h), lead: blocks[0].lead)
        }

        // Every height a run of consecutive blocks can add up to.
        private func heights(_ sizes: [ArrangeSize], gap: Double) -> [Double] {
            var out = Set<Double>()
            for start in sizes.indices {
                var height = -gap
                for size in sizes[start...] {
                    height += size.h + gap
                    out.insert(height)
                }
            }
            return out.sorted()
        }
    }

    // MARK: Settle

    private struct Sea {
        let blocks: [Block]
        let bonds: [[Double]]
        let obstacles: [Rect]
        let viewport: ArrangeSize
        let gap: Double
        private let now: [Rect]                        // each block where its lead is today
        private let wanted: [(x: Double, y: Double)]   // center of its panes today
        private let anchor: Int
        private let scale: Double
        private let slack: Double

        init(blocks: [Block], bonds: [[Double]], rects: [Rect], anchor: Int?, obstacles: [Rect],
             viewport: ArrangeSize, gap: Double) {
            self.blocks = blocks
            self.bonds = bonds
            self.obstacles = obstacles
            self.viewport = viewport
            self.gap = gap
            scale = max(1, blocks.reduce(0) { $0 + $1.size.w * $1.size.h }.squareRoot())

            let biggest = blocks.indices.max { Self.area(blocks[$0]) < Self.area(blocks[$1]) } ?? 0
            let held = anchor.flatMap { pane in blocks.firstIndex { $0.panes[pane] != nil } }
            self.anchor = held ?? biggest

            let now = blocks.indices.map { i in
                let pin = i == held ? anchor ?? blocks[i].lead : blocks[i].lead
                return Self.frame(blocks[i], pin: pin, at: rects[pin])
            }
            self.now = now

            let isTidy = zip(blocks, now).allSatisfy { block, spot in
                block.panes.allSatisfy { IslandLayout.isStill(rects[$0], IslandLayout.slot($1, in: spot)) }
            }
            slack = isTidy ? IslandLayout.tidySlack : IslandLayout.messySlack
            wanted = blocks.map { Self.center(of: $0.panes.keys.sorted().map { rects[$0] }) }
        }

        func settle() -> [Rect] {
            guard blocks.count > 1 || !obstacles.isEmpty else { return now }

            let (kin, big) = (pack(.kinFirst), pack(.biggestFirst))
            let packed = strain(kin) <= strain(big) ? kin : big
            guard isClear(now), spread(now) <= spread(packed) * slack else { return packed }
            return now
        }

        private enum Order { case kinFirst, biggestFirst }

        private func pack(_ order: Order) -> [Rect] {
            var spots = now
            spots[anchor] = Overlap.resolve(now[anchor], obstacles: obstacles, gap: gap)
            var placed = [anchor]
            var left = blocks.indices.filter { $0 != anchor }

            while let next = left.min(by: { turn($0, placed, order) < turn($1, placed, order) }) {
                spots[next] = spot(for: next, spots, placed)
                placed.append(next)
                left.removeAll { $0 == next }
            }
            return spots
        }

        // kinFirst: closest relatives of what's placed, then whoever is nearest.
        private func turn(_ i: Int, _ placed: [Int], _ order: Order) -> (Double, Double, Int) {
            let near = distance(wanted[i], wanted[anchor])
            switch order {
            case .kinFirst: return (-placed.reduce(0) { $0 + bonds[i][$1] }, near, i)
            case .biggestFirst: return (-Self.area(blocks[i]), near, i)
            }
        }

        // A whole layout's cost: how sprawled, and how far apart relatives are.
        private func strain(_ spots: [Rect]) -> Double {
            var pull = 0.0, reach = 0.0
            for i in spots.indices {
                for j in 0..<i {
                    pull += bonds[i][j]
                    reach += bonds[i][j] * distance(Self.center(of: [spots[i]]), Self.center(of: [spots[j]])) / scale
                }
            }
            return spread(spots) + (pull > 0 ? IslandLayout.bondWeight * reach / pull : 0)
        }

        // Try every slot flush with or lined up on a placed island.
        private func spot(for i: Int, _ spots: [Rect], _ placed: [Int]) -> Rect {
            let size = blocks[i].size
            let walls = placed.map { spots[$0] } + obstacles
            let taken = placed.map { spots[$0] }
            var xs = [wanted[i].x - size.w / 2], ys = [wanted[i].y - size.h / 2]
            for wall in walls {
                xs += [wall.x - gap - size.w, wall.x, wall.x + wall.w - size.w, wall.x + wall.w + gap]
                ys += [wall.y - gap - size.h, wall.y, wall.y + wall.h - size.h, wall.y + wall.h + gap]
            }

            var best: (rect: Rect, cost: Double)?
            for x in xs {
                for y in ys {
                    let r = Rect(x: x, y: y, w: size.w, h: size.h)
                    let price = cost(r, i, spots, placed, taken)
                    guard price < best?.cost ?? .infinity, walls.allSatisfy({ isApart(r, $0) }) else { continue }
                    best = (r, price)
                }
            }
            return best?.rect ?? Overlap.resolve(now[i], obstacles: walls, gap: gap)
        }

        private func cost(_ r: Rect, _ i: Int, _ spots: [Rect], _ placed: [Int], _ taken: [Rect]) -> Double {
            let middle = Self.center(of: [r])
            let drift = distance(middle, wanted[i]) / scale

            var pull = 0.0, reach = 0.0
            for j in placed {
                pull += bonds[i][j]
                reach += bonds[i][j] * distance(middle, Self.center(of: [spots[j]])) / scale
            }
            let bond = pull > 0 ? reach / pull : 0
            return spread(taken + [r]) + IslandLayout.driftWeight * drift + IslandLayout.bondWeight * bond
        }

        // 1.0 = as small on screen as this much area can get.
        private func spread(_ frames: [Rect]) -> Double {
            guard let bounds = ArrangeEngine.bounds(frames) else { return 0 }
            return IslandLayout.fit(bounds, viewport) * (viewport.w * viewport.h).squareRoot() / scale
        }

        private func isClear(_ frames: [Rect]) -> Bool {
            frames.indices.allSatisfy { i in
                obstacles.allSatisfy { isApart(frames[i], $0) } && frames[..<i].allSatisfy { isApart(frames[i], $0) }
            }
        }

        private func isApart(_ a: Rect, _ b: Rect) -> Bool {
            let air = max(a.x - b.x - b.w, b.x - a.x - a.w, a.y - b.y - b.h, b.y - a.y - a.h)
            return air >= gap - IslandLayout.stillness
        }

        private func distance(_ a: (x: Double, y: Double), _ b: (x: Double, y: Double)) -> Double {
            hypot(a.x - b.x, a.y - b.y)
        }

        private static func area(_ b: Block) -> Double { b.size.w * b.size.h }

        // The block's canvas frame that leaves `pin` at `at`.
        private static func frame(_ b: Block, pin: Int, at: Rect) -> Rect {
            let inset = b.panes[pin]!
            let top = at.y + at.h + inset.y
            return Rect(x: at.x - inset.x, y: top - b.size.h, w: b.size.w, h: b.size.h)
        }

        // Weighted by area: a tiny stray doesn't drag the island's center.
        private static func center(of rects: [Rect]) -> (x: Double, y: Double) {
            let total = max(1, rects.reduce(0) { $0 + $1.w * $1.h })
            let x = rects.reduce(0) { $0 + ($1.x + $1.w / 2) * $1.w * $1.h }
            let y = rects.reduce(0) { $0 + ($1.y + $1.h / 2) * $1.w * $1.h }
            return (x / total, y / total)
        }
    }

    // A block's y-down offset, on the y-up canvas.
    private static func slot(_ at: Rect, in spot: Rect) -> Rect {
        Rect(x: spot.x + at.x, y: spot.y + spot.h - at.y - at.h, w: at.w, h: at.h)
    }

    private static func isStill(_ a: Rect, _ b: Rect) -> Bool {
        abs(a.x - b.x) < stillness && abs(a.y - b.y) < stillness
    }

    private static func fit(_ bounds: Rect, _ viewport: ArrangeSize) -> Double {
        max(bounds.w / max(1, viewport.w), bounds.h / max(1, viewport.h))
    }
}
