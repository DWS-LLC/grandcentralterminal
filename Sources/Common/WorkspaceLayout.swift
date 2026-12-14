public enum WorkspaceLayout {
    /// Compacts world-space frames in stable input order, keeping `anchor` and every
    /// index in `manual` at its original position.
    /// The viewport is a scoring target, not a limit on the available space.
    public static func place(_ rects: [Rect], anchor: Int, lead: Int? = nil, parents: [Int?],
                             obstacles: [Rect], grouped: Bool, viewport: ArrangeSize,
                             gap: Double, previous: [Rect]? = nil, manual: Set<Int> = []) -> [Rect]? {
        guard rects.indices.contains(anchor), parents.count == rects.count else { return nil }
        let preferredLead = lead ?? rects.indices.first { parents[$0] == nil } ?? rects.startIndex
        guard rects.indices.contains(preferredLead) else { return nil }

        let automatic = rects.indices.filter { !manual.contains($0) }
        let overlap = firstOverlap(rects)
        let occupied = rects.reduce(rects[anchor], union)
        func avoidsObstacles(_ frames: [Rect], bounds: Rect) -> Bool {
            if grouped {
                let padded = footprint(bounds, grouped: true)
                return obstacles.allSatisfy { separated(padded, $0, by: 0) }
            }
            return obstacles.allSatisfy { obstacle in frames.allSatisfy { separated($0, obstacle, by: 0) } }
        }
        let currentValid = overlap == nil && avoidsObstacles(rects, bounds: occupied)
        guard let first = automatic.first else { return currentValid ? rects : nil }

        let lead = manual.contains(preferredLead) ? first : preferredLead
        let fixedIndices = rects.indices.filter { $0 == anchor || manual.contains($0) }
        let fixedBounds = fixedIndices.reduce(rects[anchor]) { union($0, rects[$1]) }
        let fixedFootprint = footprint(fixedBounds, grouped: grouped)
        for (offset, i) in fixedIndices.enumerated() {
            guard fixedIndices.prefix(offset).allSatisfy({ separated(rects[i], rects[$0], by: 0) }) else { return nil }
        }
        guard obstacles.allSatisfy({ obstacle in
            grouped ? separated(fixedFootprint, obstacle, by: 0)
                    : fixedIndices.allSatisfy { separated(rects[$0], obstacle, by: 0) }
        }) else { return nil }

        // A focused manual pane remains fixed without becoming the center of the packing.
        let pinned = manual.contains(anchor) ? lead : anchor
        let fixed = rects[pinned]

        func fit(_ bounds: Rect) -> Double { rank(footprint(bounds, grouped: grouped), viewport, 0).fit }
        let currentFit = fit(automatic.reduce(fixed) { union($0, rects[$1]) })
        // The largest single pane bounds the best possible fit.
        let bestPossibleFit = automatic.reduce(0.0) { max($0, fit(rects[$1])) }
        if currentValid {
            if let previous, nearPrevious(rects, previous, indices: automatic, lead: lead) { return rects }
            if currentFit <= bestPossibleFit + movementStep { return rects }
        }

        // A single move can only resolve a pairwise overlap by changing one of its panes.
        // Otherwise consider only the four extent-defining panes (or the first blocked pane).
        let shortlist: [Int]
        if let (a, b) = overlap {
            shortlist = [a, b]
        } else if !currentValid, !grouped,
                  let blocked = rects.indices.first(where: { i in
                      obstacles.contains { !separated(rects[i], $0, by: 0) }
                  }) {
            shortlist = [blocked]
        } else {
            let indices = !currentValid && grouped ? Array(rects.indices) : automatic
            shortlist = [indices.min { rects[$0].x < rects[$1].x }!,
                         indices.min { rects[$0].y < rects[$1].y }!,
                         indices.max { rects[$0].x + rects[$0].w < rects[$1].x + rects[$1].w }!,
                         indices.max { rects[$0].y + rects[$0].h < rects[$1].y + rects[$1].h }!]
        }
        var bestMove: (index: Int, frame: Rect)?
        var bestScore = currentValid ? currentFit : Double.infinity
        var tried = Set<Int>()
        for i in shortlist where i != anchor && (!currentValid || i != pinned) && !manual.contains(i)
            && tried.insert(i).inserted {
            guard overlap == nil || firstOverlap(rects, excluding: i) == nil else { continue }
            let fitStart = automatic.first { $0 != i } ?? i
            let fitBounds = automatic.reduce(rects[fitStart]) { $1 == i ? $0 : union($0, rects[$1]) }
            if currentValid && fit(fitBounds) + movementStep >= bestScore { continue }
            let placed = rects.indices.filter { $0 != i }
            let bounds = placed.reduce(rects[anchor]) { union($0, rects[$1]) }
            // Unmoved panes must already clear independent obstacles. For groups,
            // `position` checks the entire padded union, including unmoved panes.
            if !currentValid && !grouped && obstacles.contains(where: { obstacle in
                placed.contains { !separated(rects[$0], obstacle, by: 0) }
            }) { continue }
            guard let next = position(rects[i], near: rects[i], frames: rects, placed: placed,
                                      bounds: bounds, fitBounds: fitBounds, obstacles: obstacles, grouped: grouped,
                                      viewport: viewport, gap: currentValid ? gap : 0,
                                      goal: currentValid ? .improve : .repair) else { continue }
            let score = currentValid ? fit(union(fitBounds, next)) + movement(rects[i], next, viewport)
                                     : distance(rects[i], next)
            if score < bestScore {
                bestMove = (i, next)
                bestScore = score
            }
        }
        // A legal one-pane repair wins over a full repack. For valid input,
        // skip repacking if the best result is already within the cost of two moves.
        if !currentValid || bestScore <= bestPossibleFit + 2 * movementStep {
            if let move = bestMove {
                var result = rects
                result[move.index] = move.frame
                return result
            }
            if currentValid { return rects }
        }

        // Without manual panes, try dimension-only slots first so changing focus
        // on an unpacked workspace doesn't change its canonical shape.
        var packed: [Rect]?
        if fixedIndices.count == 1, pinned == anchor {
            let origin = Rect(x: 0, y: 0, w: rects[lead].w, h: rects[lead].h)
            if var canonical = pack(rects, pinned: lead, at: origin, fixedIndices: [lead], manual: manual,
                                    lead: lead, parents: parents, obstacles: [], grouped: grouped,
                                    viewport: viewport, gap: gap) {
                let reference = canonical[pinned]
                for i in canonical.indices where i != pinned {
                    canonical[i].x = fixed.x + (canonical[i].x - reference.x)
                    canonical[i].y = fixed.y + (canonical[i].y - reference.y)
                }
                canonical[pinned] = fixed
                if firstOverlap(canonical) == nil, avoidsObstacles(canonical, bounds: canonical.reduce(fixed, union)) {
                    packed = canonical
                }
            }
        }
        func packAroundFixed(gap: Double) -> [Rect]? {
            var pin = pinned
            var seed = fixed
            var placed = fixedIndices
            if pinned != anchor {
                func canPin(_ i: Int) -> Bool {
                    let pane = rects[i]
                    let occupied = footprint(union(fixedBounds, pane), grouped: grouped)
                    return fixedIndices.allSatisfy { separated(pane, rects[$0], by: 0) }
                        && obstacles.allSatisfy { separated(grouped ? occupied : pane, $0, by: 0) }
                }
                if let stable = canPin(pinned) ? pinned : automatic.first(where: canPin) {
                    pin = stable
                    seed = rects[stable]
                } else {
                    // Seed the pack near the original lead if no automatic pane can stay put.
                    guard let next = position(fixed, near: fixed, frames: rects, placed: placed,
                                              bounds: fixedBounds, fitBounds: fixed, obstacles: obstacles,
                                              grouped: grouped, viewport: viewport, gap: gap, goal: .repair) else { return nil }
                    seed = next
                }
                placed.append(pin)
            }
            return pack(rects, pinned: pin, at: seed, fixedIndices: placed, manual: manual,
                        lead: pinned == anchor ? lead : pin, parents: parents, obstacles: obstacles, grouped: grouped,
                        viewport: viewport, gap: gap)
        }
        if packed == nil { packed = packAroundFixed(gap: gap) }
        if !currentValid {
            // A preferred gap can't make a collision-free arrangement unusable.
            return packed ?? (gap == 0 ? nil : packAroundFixed(gap: 0))
        }
        if let packed {
            let packedFit = fit(automatic.reduce(packed[pinned]) { union($0, packed[$1]) })
            let cost = automatic.reduce(packedFit) { $0 + movement(rects[$1], packed[$1], viewport) }
            if cost < bestScore { return packed }
        }
        guard let move = bestMove else { return rects }
        var improved = rects
        improved[move.index] = move.frame
        return improved
    }

    // Charge two percentage points of viewport fit per moved pane, plus five
    // percentage points per viewport-length traveled (Manhattan, per axis).
    private static let movementStep = 0.02

    private static func movement(_ a: Rect, _ b: Rect, _ viewport: ArrangeSize) -> Double {
        guard a.x != b.x || a.y != b.y else { return 0 }
        return movementStep + 0.05 * (abs(a.x - b.x) / max(1, viewport.w) + abs(a.y - b.y) / max(1, viewport.h))
    }

    private static func nearPrevious(_ frames: [Rect], _ previous: [Rect], indices: [Int], lead: Int) -> Bool {
        guard frames.count == previous.count else { return false }
        let dx = frames[lead].x - previous[lead].x
        let dy = frames[lead].y - previous[lead].y
        let drift = 16.0
        return indices.allSatisfy { i in
            let a = frames[i], b = previous[i]
            return a.w == b.w && a.h == b.h && abs(a.x - b.x - dx) <= drift && abs(a.y - b.y - dy) <= drift
        }
    }

    private static func firstOverlap(_ frames: [Rect], excluding excluded: Int? = nil) -> (Int, Int)? {
        for i in frames.indices where i != excluded {
            for j in 0..<i where j != excluded && !separated(frames[i], frames[j], by: 0) {
                return (j, i)
            }
        }
        return nil
    }

    private static func pack(_ rects: [Rect], pinned: Int, at fixed: Rect, fixedIndices: [Int], manual: Set<Int>,
                             lead: Int, parents: [Int?], obstacles: [Rect], grouped: Bool,
                             viewport: ArrangeSize, gap: Double) -> [Rect]? {
        let movers = rects.indices.filter { $0 != pinned && !manual.contains($0) }
        func reference(_ i: Int) -> Int {
            if let p = parents[i], rects.indices.contains(p), p != i, !manual.contains(p) { return p }
            return lead
        }
        func score(_ frames: [Rect], bounds: Rect) -> Score {
            let proximity = movers.reduce(0.0) { $0 + distance(frames[$1], frames[reference($1)]) }
            return rank(footprint(bounds, grouped: grouped), viewport, proximity)
        }

        var best: [Rect]?
        var bestScore: Score?

        // Large panes first can reserve space a small pane would otherwise split.
        let largestFirst = movers.sorted {
            let a = rects[$0], b = rects[$1]
            let aa = a.w * a.h, ba = b.w * b.h
            return aa == ba ? $0 < $1 : aa > ba
        }
        for order in largestFirst == movers ? [movers] : [movers, largestFirst] {
            var frames = rects
            frames[pinned] = fixed
            var placed = fixedIndices
            var bounds = fixedIndices.reduce(fixed) { union($0, frames[$1]) }
            var fitBounds = fixed
            for i in order {
                let p = reference(i)
                let near = placed.contains(p) ? frames[p] : fixed
                guard let next = position(rects[i], near: near, frames: frames, placed: placed,
                                          bounds: bounds, fitBounds: fitBounds, obstacles: obstacles, grouped: grouped,
                                          viewport: viewport, gap: gap, goal: .pack) else { break }
                frames[i] = next
                bounds = union(bounds, next)
                fitBounds = union(fitBounds, next)
                placed.append(i)
            }
            guard placed.count == rects.count else { continue }
            let candidateScore = score(frames, bounds: fitBounds)
            if bestScore.map({ candidateScore < $0 }) ?? true {
                best = frames
                bestScore = candidateScore
            }
        }
        return best
    }

    private typealias Score = (fit: Double, area: Double, proximity: Double)
    private enum Goal { case pack, improve, repair }

    private static func position(_ size: Rect, near: Rect, frames: [Rect], placed: [Int],
                                 bounds: Rect, fitBounds: Rect, obstacles: [Rect], grouped: Bool,
                                 viewport: ArrangeSize, gap: Double, goal: Goal) -> Rect? {
        // Combine contacts on both axes so corners and slots between blockers
        // are available without moving an already placed pane.
        var xs = [near.x + (near.w - size.w) / 2]
        var ys = [near.y + (near.h - size.h) / 2]
        func contacts(_ r: Rect, clearance: Double, inset: Rect) {
            xs.append(r.x - clearance - (inset.x + inset.w))
            xs.append(r.x + r.w + clearance - inset.x)
            ys.append(r.y - clearance - (inset.y + inset.h))
            ys.append(r.y + r.h + clearance - inset.y)
        }
        let pane = Rect(x: 0, y: 0, w: size.w, h: size.h)
        for i in placed {
            let r = frames[i]
            contacts(r, clearance: gap, inset: pane)
            xs.append(r.x)
            xs.append(r.x + r.w - size.w)
            ys.append(r.y)
            ys.append(r.y + r.h - size.h)
        }
        let padded = footprint(pane, grouped: grouped)
        for obstacle in obstacles {
            contacts(obstacle, clearance: gap, inset: pane)
            if grouped { contacts(obstacle, clearance: 0, inset: padded) }
        }

        var best: Rect?
        var bestScore: Score?
        var seenX = Set<Double>(), seenY = Set<Double>()
        let uniqueY = ys.filter { seenY.insert($0).inserted }
        for x in xs where seenX.insert(x).inserted {
            for y in uniqueY {
                let r = Rect(x: x, y: y, w: size.w, h: size.h)
                let packingScore = rank(footprint(union(fitBounds, r), grouped: grouped), viewport, distance(r, near))
                let candidateScore: Score
                switch goal {
                case .pack: candidateScore = packingScore
                case .improve:
                    candidateScore = (packingScore.fit + movement(size, r, viewport), packingScore.fit, packingScore.area)
                case .repair: candidateScore = (packingScore.proximity, packingScore.fit, packingScore.area)
                }
                if let bestScore, !(candidateScore < bestScore) { continue }
                guard placed.allSatisfy({ separated(r, frames[$0], by: gap) }),
                      obstacles.allSatisfy({ separated(r, $0, by: gap)
                          && (!grouped || separated(footprint(union(bounds, r), grouped: true), $0, by: 0)) }) else { continue }
                best = r
                bestScore = candidateScore
            }
        }
        return best
    }

    private static func footprint(_ bounds: Rect, grouped: Bool) -> Rect {
        // Padding the running union is equivalent to padding its member frames.
        grouped ? GroupGeometry.bounds(frames: [bounds])! : bounds
    }

    private static func rank(_ bounds: Rect, _ viewport: ArrangeSize, _ proximity: Double) -> Score {
        (max(bounds.w / max(1, viewport.w), bounds.h / max(1, viewport.h)),
         bounds.w * bounds.h, proximity)
    }

    private static func distance(_ a: Rect, _ b: Rect) -> Double {
        abs((a.x - b.x) + (a.w - b.w) / 2) + abs((a.y - b.y) + (a.h - b.h) / 2)
    }

    private static func union(_ a: Rect, _ b: Rect) -> Rect {
        let x = min(a.x, b.x), y = min(a.y, b.y)
        return Rect(x: x, y: y, w: max(a.x + a.w, b.x + b.w) - x,
                    h: max(a.y + a.h, b.y + b.h) - y)
    }

    private static func separated(_ a: Rect, _ b: Rect, by gap: Double) -> Bool {
        a.x + a.w + gap <= b.x || b.x + b.w + gap <= a.x
            || a.y + a.h + gap <= b.y || b.y + b.h + gap <= a.y
    }
}
