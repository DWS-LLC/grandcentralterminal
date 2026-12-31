// Flight plans: panes travel to new spots without crossing each other.
//
//   direct        a ─────────► a'        nothing in the way
//
//   around        a ──╮ ┌───┐            something sits there: shortest way
//                     ╰─┤ x ├─► a'       past its corners
//
//   wait          a ····──────► a'       something is passing: leave later
//
//   step aside    a ─► (p) ──► b's spot  a swap: one makes room, then goes in
//                 b ─────────► a's spot
//
// Panes are planned one at a time. Everyone not planned yet is a wall where
// it stands, everyone planned is a wall where it lands, so a plan can always
// be flown after the others. Then it leaves as early as it can without
// touching a pane in flight, which is mostly right away.
//
// Pure math in world coordinates. Panes keep their size.

import Foundation

public enum PaneRoutes {
    public struct Mover: Sendable {
        public var from: Rect
        public var to: Rect
        public init(from: Rect, to: Rect) { self.from = from; self.to = to }
    }

    public struct Point: Sendable, Equatable {
        public var x: Double
        public var y: Double
        public init(x: Double, y: Double) { self.x = x; self.y = y }
    }

    /// A pane's origin over time. It rests at either end.
    public struct Track: Sendable {
        struct Knot: Sendable {
            var t: Double
            var p: Point
        }

        var knots: [Knot]

        public var end: Double { knots[knots.count - 1].t }

        public func origin(at t: Double) -> Point {
            var next = 0
            return origin(at: t, after: &next)
        }

        // `next` walks along with t: the first knot after it.
        func origin(at t: Double, after next: inout Int) -> Point {
            while next < knots.count, knots[next].t <= t { next += 1 }
            guard next < knots.count else { return knots[knots.count - 1].p }
            guard next > 0 else { return knots[0].p }

            let a = knots[next - 1], b = knots[next]
            let u = (t - a.t) / (b.t - a.t)
            return Point(x: a.p.x + (b.p.x - a.p.x) * u, y: a.p.y + (b.p.y - a.p.y) * u)
        }

        /// The same flight for something riding along at an offset.
        public func shifted(x: Double, y: Double) -> Track {
            Track(knots: knots.map { Knot(t: $0.t, p: Point(x: $0.p.x + x, y: $0.p.y + y)) })
        }
    }

    /// One track per mover, in order. `leg` is how long a direct flight
    /// takes; a plan longer than `limit` is sped up to fit. Nil: walled in,
    /// there is no clean way.
    public static func plan(_ movers: [Mover], around walls: [Rect], leg: Double, limit: Double) -> [Track?] {
        var planner = Planner(movers, walls: walls, leg: leg)
        planner.run()
        var tracks = planner.tracks

        // Rare: they boxed each other in. Clear the floor and start over.
        if tracks.contains(where: { $0 == nil }) {
            var retry = Planner(movers, walls: walls, leg: leg)
            retry.scatter()
            retry.run()
            if stuck(retry.tracks) < stuck(tracks) { tracks = retry.tracks }
        }

        let total = tracks.compactMap { $0?.end }.max() ?? 0
        guard total > limit else { return tracks }

        // Everyone speeds up alike, so what missed still misses.
        let rate = limit / total
        return tracks.map { track in
            track.map { Track(knots: $0.knots.map { .init(t: $0.t * rate, p: $0.p) }) }
        }
    }

    private static func stuck(_ tracks: [Track?]) -> Int { tracks.filter { $0 == nil }.count }

    // MARK: Geometry

    // Flush is fine, and so is float dust.
    private static let graze = 0.01

    // Where `size`'s origin can't be without touching `wall`.
    static func shadow(of wall: Rect, for size: Rect) -> Rect {
        Rect(x: wall.x - size.w + graze, y: wall.y - size.h + graze,
             w: wall.w + size.w - 2 * graze, h: wall.h + size.h - 2 * graze)
    }

    // Whether the segment a-b enters `r` (slab clipping).
    static func crosses(_ a: Point, _ b: Point, _ r: Rect) -> Bool {
        var enter = 0.0, leave = 1.0
        for (from, step, low, high) in [(a.x, b.x - a.x, r.x, r.x + r.w), (a.y, b.y - a.y, r.y, r.y + r.h)] {
            if step == 0 {
                guard from > low, from < high else { return false }
                continue
            }
            let u = (low - from) / step, v = (high - from) / step
            enter = max(enter, min(u, v))
            leave = min(leave, max(u, v))
            guard enter < leave else { return false }
        }
        return true
    }

    // MARK: Planner

    private struct Planner {
        // Straight pieces an eased leg is made of.
        private static let easeSteps = 12
        // Takeoff slots tried per leg.
        private static let slotsPerLeg = 8.0

        let movers: [Mover]
        let walls: [Rect]
        let leg: Double
        private(set) var tracks: [Track?]

        private var at: [Rect]          // where each waits: its start, or where it stepped aside
        private var waiting: [Int]      // not planned yet, in landing order
        private var landed = [Int]()
        private var steppedAside = Set<Int>()
        private var left = Set<Int>()   // went all the way out
        private let wallExempt: [Set<Int>]
        private let exempt: [Set<Int>]
        private let reach: Double       // the longest direct flight
        private var starts: Ahead       // who blocks whom from sliding out of `at`
        private var spots: Ahead        // same, for where they're going

        init(_ movers: [Mover], walls: [Rect], leg: Double) {
            self.movers = movers
            self.walls = walls
            self.leg = leg
            at = movers.map(\.from)
            tracks = movers.map { Track(knots: [.init(t: 0, p: Self.origin($0.from))]) }
            reach = movers.map { hypot($0.to.x - $0.from.x, $0.to.y - $0.from.y) }.max() ?? 0
            starts = Ahead(count: movers.count)
            spots = Ahead(count: movers.count)

            // Already touching, or told to: nothing to avoid there.
            wallExempt = movers.map { m in
                Set(walls.indices.filter { Overlap.overlaps(m.from, walls[$0]) || Overlap.overlaps(m.to, walls[$0]) })
            }
            exempt = movers.indices.map { i in
                Set(movers.indices.filter {
                    $0 != i && (Overlap.overlaps(movers[i].from, movers[$0].from)
                        || Overlap.overlaps(movers[i].to, movers[$0].to))
                })
            }
            waiting = []
            for i in movers.indices {
                for j in movers.indices where j != i && !exempt[i].contains(j) {
                    spots.waiting[i][j] = Self.headings(from: movers[i].to, toward: movers[j].to)
                }
                spots.landed[i] = spots.waiting[i]
                spots.walls[i] = solid(for: i).reduce(into: []) { $0.formUnion(Self.headings(from: movers[i].to, toward: $1)) }
                chart(i)
            }
            waiting = landingOrder(Array(movers.indices), landed: [])
        }

        mutating func run() {
            while let first = waiting.first {
                if landNext(.politely) || stepAside(for: first) || landNext(.anyway) || leaveNext() { continue }

                // Boxed in for good: it flies straight through.
                tracks[first] = nil
                waiting.removeFirst()
            }
        }

        // MARK: Land

        // Neither seals off a spot someone still needs: that's final. Shutting
        // in a pane that's yet to leave isn't, it may find a bent way out, so
        // `anyway` does it when nobody can land otherwise.
        private enum Manners { case politely, anyway }

        private mutating func landNext(_ manners: Manners) -> Bool {
            let now = stuck(waiting, landed: landed)
            for i in waiting {
                guard isFree(movers[i].to, for: i) else { continue }

                let rest = waiting.filter { $0 != i }
                let then = stuck(rest, landed: landed + [i])
                guard then.spots <= now.spots, manners == .anyway || then.starts <= now.starts else { continue }
                guard slipThrough(i) || goAround(i) else { continue }

                waiting = rest
                landed.append(i)
                return true
            }
            return false
        }

        // An order in which every spot is still reachable when its turn comes.
        // Found backwards: whatever can slide straight out of the finished
        // layout goes in last.
        private func landingOrder(_ ids: [Int], landed: [Int]) -> [Int] {
            let (order, stuck) = unstack(ids, spots, landed: landed)
            return stuck.reversed() + order.reversed()
        }

        // Spots that can't be reached, and panes that can't get out.
        private func stuck(_ ids: [Int], landed: [Int]) -> (spots: Int, starts: Int) {
            (unstack(ids, spots, landed: landed).stuck.count, unstack(ids, starts, landed: landed).stuck.count)
        }

        // Takes panes off a layout one by one, each sliding straight out.
        private func unstack(_ ids: [Int], _ ahead: Ahead, landed: [Int]) -> (order: [Int], stuck: [Int]) {
            var left = ids.sorted { (distance($0), $0) > (distance($1), $1) }
            var order = [Int]()

            // Panes in the way, per heading. Taking one off only lowers counts.
            var counts = left.map { i -> [Int] in
                Headings.each.map { h in
                    left.reduce(0) { $0 + (ahead.waiting[i][$1].contains(h) ? 1 : 0) }
                        + landed.reduce(ahead.walls[i].contains(h) ? 1 : 0) { $0 + (ahead.landed[i][$1].contains(h) ? 1 : 0) }
                }
            }
            while let n = counts.firstIndex(where: { $0.contains(0) }) {
                let gone = left.remove(at: n)
                counts.remove(at: n)
                order.append(gone)
                for (k, i) in left.enumerated() {
                    let freed = ahead.waiting[i][gone]
                    guard !freed.isEmpty else { continue }
                    for (h, heading) in Headings.each.enumerated() where freed.contains(heading) { counts[k][h] -= 1 }
                }
            }
            return (order, left)
        }

        private func distance(_ i: Int) -> Double {
            hypot(movers[i].to.x - at[i].x, movers[i].to.y - at[i].y)
        }

        // MARK: Slide tables

        private struct Headings: OptionSet {
            let rawValue: UInt8
            static let right = Headings(rawValue: 1), left = Headings(rawValue: 2)
            static let up = Headings(rawValue: 4), down = Headings(rawValue: 8)
            static let each = [right, left, up, down]
        }

        // Row i: in which headings each pane or wall blocks i.
        private struct Ahead {
            var waiting: [[Headings]]
            var landed: [[Headings]]
            var walls: [Headings]

            init(count n: Int) {
                waiting = Array(repeating: Array(repeating: [], count: n), count: n)
                landed = waiting
                walls = Array(repeating: [], count: n)
            }
        }

        // Pane i waits somewhere new: redo its row and column.
        private mutating func chart(_ i: Int) {
            for j in movers.indices where j != i && !exempt[i].contains(j) {
                starts.waiting[i][j] = Self.headings(from: at[i], toward: at[j])
                starts.waiting[j][i] = Self.headings(from: at[j], toward: at[i])
                starts.landed[i][j] = Self.headings(from: at[i], toward: movers[j].to)
            }
            starts.walls[i] = solid(for: i).reduce(into: []) { $0.formUnion(Self.headings(from: at[i], toward: $1)) }
        }

        private static func headings(from r: Rect, toward o: Rect) -> Headings {
            var out: Headings = []
            if o.y < r.y + r.h - graze, o.y + o.h > r.y + graze {
                if o.x + o.w > r.x + graze { out.insert(.right) }
                if o.x < r.x + r.w - graze { out.insert(.left) }
            }
            if o.x < r.x + r.w - graze, o.x + o.w > r.x + graze {
                if o.y + o.h > r.y + graze { out.insert(.up) }
                if o.y < r.y + r.h - graze { out.insert(.down) }
            }
            return out
        }

        // MARK: Step aside

        // Nobody can land. Whoever is in the way of the next one moves to the
        // nearest spot nobody needs; failing that, anyone who can.
        private mutating func stepAside(for next: Int) -> Bool {
            let shutIn = stuck(waiting, landed: landed).starts
            let movable = waiting.filter { !steppedAside.contains($0) }
            let blockers = movable.filter { $0 != next && Overlap.overlaps(at[$0], movers[next].to) }
            for group in [blockers, movable] {
                let exits = group.compactMap { i in spareSpot(i).map { (id: i, spot: $0) } }
                    .sorted { gap(at[$0.id], $0.spot) < gap(at[$1.id], $1.spot) }
                guard let exit = exits.first(where: { stuckStarts(moving: $0.id, to: $0.spot) <= shutIn }) else { continue }

                fly(exit.id, [Self.origin(at[exit.id]), Self.origin(exit.spot)])
                at[exit.id] = exit.spot
                chart(exit.id)
                steppedAside.insert(exit.id)
                return true
            }
            return false
        }

        private mutating func stuckStarts(moving i: Int, to spot: Rect) -> Int {
            let old = at[i]
            at[i] = spot
            chart(i)
            defer {
                at[i] = old
                chart(i)
            }
            return stuck(waiting, landed: landed).starts
        }

        // Straight out in some direction, to the first place clear of every
        // pane and every landing spot.
        private func spareSpot(_ i: Int) -> Rect? {
            let r = at[i]
            let blocked = standing(for: i)
            let taken = blocked + movers.map(\.to)
            let everything = ArrangeEngine.bounds(taken + [r]) ?? r
            var best: Rect?
            for h in Headings.each {
                let ahead = taken.filter { Self.headings(from: r, toward: $0).contains(h) } + [everything]
                let stops = ahead.map { past($0, from: r, h) }
                    .sorted { gap(r, $0) < gap(r, $1) }
                guard let spot = stops.first(where: { s in taken.allSatisfy { !touches(s, $0) } }),
                      isClear(Self.origin(r), Self.origin(spot), blocked.map { shadow(of: $0, for: r) }),
                      best.map({ gap(r, spot) < gap(r, $0) }) ?? true else { continue }
                best = spot
            }
            return best
        }

        // Everyone out, outermost first.
        mutating func scatter() {
            for i in unstack(waiting, starts, landed: []).order { _ = leave(i) }
        }

        // No straight way out for anyone: one pane takes the corners.
        private mutating func leaveNext() -> Bool {
            let inside = waiting.filter { !left.contains($0) }
            return (inside.filter { !steppedAside.contains($0) } + inside.filter(steppedAside.contains))
                .contains { leave($0) }
        }

        // Past all the others, with a lane between that the biggest pane fits
        // through: out there nobody blocks anybody.
        private mutating func leave(_ i: Int) -> Bool {
            let r = at[i]
            let lane = movers.map { max($0.from.w, $0.from.h) }.max() ?? 0
            guard let crowd = ArrangeEngine.bounds(walls + at + movers.map(\.to)) else { return false }

            let wide = Rect(x: crowd.x - lane, y: crowd.y - lane, w: crowd.w + 2 * lane, h: crowd.h + 2 * lane)
            for spot in Headings.each.map({ past(wide, from: r, $0) }).sorted(by: { gap(r, $0) < gap(r, $1) }) {
                guard let path = path(i, to: spot) else { continue }

                fly(i, path)
                at[i] = spot
                chart(i)
                left.insert(i)
                return true
            }
            return false
        }

        private func past(_ o: Rect, from r: Rect, _ h: Headings) -> Rect {
            var out = r
            if h == .right { out.x = o.x + o.w }
            if h == .left { out.x = o.x - r.w }
            if h == .up { out.y = o.y + o.h }
            if h == .down { out.y = o.y - r.h }
            return out
        }

        private func gap(_ a: Rect, _ b: Rect) -> Double { abs(a.x - b.x) + abs(a.y - b.y) }

        private func touches(_ a: Rect, _ b: Rect) -> Bool {
            let p = Self.origin(a)
            return crosses(p, p, shadow(of: b, for: a))
        }

        // MARK: Path

        private func solid(for i: Int) -> [Rect] {
            walls.indices.filter { !wallExempt[i].contains($0) }.map { walls[$0] }
        }

        // The world once everyone planned so far has landed.
        private func standing(for i: Int) -> [Rect] {
            solid(for: i)
                + waiting.filter { $0 != i && !exempt[i].contains($0) }.map { at[$0] }
                + landed.filter { !exempt[i].contains($0) }.map { movers[$0].to }
        }

        private func isFree(_ spot: Rect, for i: Int) -> Bool {
            standing(for: i).allSatisfy { !touches(spot, $0) }
        }

        private func isClear(_ a: Point, _ b: Point, _ shadows: [Rect]) -> Bool {
            shadows.allSatisfy { !crosses(a, b, $0) }
        }

        // Shortest way past the walls: A* over their corners. Nil when the
        // spot is taken or can't be reached.
        private func path(_ i: Int, to goal: Rect) -> [Point]? {
            let (start, end) = (Self.origin(at[i]), Self.origin(goal))
            let shadows = standing(for: i).map { shadow(of: $0, for: goal) }
            guard isClear(end, end, shadows) else { return nil }
            if isClear(start, end, shadows) { return [start, end] }

            let corners = shadows.flatMap { s -> [Point] in
                let (l, r, b, t) = (s.x - graze, s.x + s.w + graze, s.y - graze, s.y + s.h + graze)
                return [Point(x: l, y: b), Point(x: r, y: b), Point(x: l, y: t), Point(x: r, y: t)]
            }
            let nodes = [start, end] + corners.filter { isClear($0, $0, shadows) }
            return search(nodes, shadows)
        }

        // From node 0 to node 1.
        private func search(_ nodes: [Point], _ shadows: [Rect]) -> [Point]? {
            var cost = [Double](repeating: .infinity, count: nodes.count)
            var via = [Int](repeating: 0, count: nodes.count)
            var open = Set([0]), closed = Set<Int>()
            let ahead = nodes.map { length($0, nodes[1]) }
            cost[0] = 0

            while let n = open.min(by: { (cost[$0] + ahead[$0], $0) < (cost[$1] + ahead[$1], $1) }) {
                if n == 1 { return trace(via, nodes) }
                open.remove(n)
                closed.insert(n)
                for m in nodes.indices where !closed.contains(m) {
                    let total = cost[n] + length(nodes[n], nodes[m])
                    guard total < cost[m], isClear(nodes[n], nodes[m], shadows) else { continue }
                    cost[m] = total
                    via[m] = n
                    open.insert(m)
                }
            }
            return nil
        }

        private func trace(_ via: [Int], _ nodes: [Point]) -> [Point] {
            var path = [nodes[1]]
            var n = 1
            while n != 0 {
                n = via[n]
                path.append(nodes[n])
            }
            return path.reversed()
        }

        // MARK: Fly

        // Straight there, past spots that are taken later but not yet.
        private mutating func slipThrough(_ i: Int) -> Bool {
            let (start, end) = (Self.origin(at[i]), Self.origin(movers[i].to))
            let parked = solid(for: i) + waiting.filter { $0 != i && !exempt[i].contains($0) }.map { at[$0] }
            guard isClear(start, end, parked.map { shadow(of: $0, for: at[i]) }) else { return false }
            return takeOff(i, [start, end], .onlyInTraffic)
        }

        private mutating func goAround(_ i: Int) -> Bool {
            guard let path = path(i, to: movers[i].to) else { return false }
            fly(i, path)
            return true
        }

        private mutating func fly(_ i: Int, _ path: [Point]) {
            _ = takeOff(i, path, .whenever)
        }

        // `whenever` may wait for an empty sky. That's always safe for a path
        // clear of every landing spot, and only for one.
        private enum Patience { case onlyInTraffic, whenever }

        // Adds a leg to the pane's track at the first slot that misses
        // everyone in the air.
        private mutating func takeOff(_ i: Int, _ path: [Point], _ patience: Patience) -> Bool {
            guard let sofar = tracks[i] else { return false }

            let traffic = tracks.indices.filter { $0 != i && !exempt[i].contains($0) }
                .compactMap { j in tracks[j].flatMap { $0.end > 0 || landed.contains(j) ? (track: $0, size: at[j]) : nil } }
            let clear = traffic.map(\.track.end).max() ?? 0
            let flight = eased(path)
            var takeoff = sofar.end
            while true {
                let isLast = takeoff >= clear
                let track = Track(knots: sofar.knots + flight.map { .init(t: $0.t + takeoff, p: $0.p) })
                let isSafe = isLast && patience == .whenever
                if isSafe || traffic.allSatisfy({ !collide(track, at[i], $0.track, $0.size, from: sofar.end) }) {
                    tracks[i] = track
                    return true
                }
                if isLast { return false }
                takeoff = min(takeoff + leg / Self.slotsPerLeg, clear)
            }
        }

        // Slow out, slow in, over the whole path. Corners are knots of their
        // own, so the straight pieces never cut one.
        private func eased(_ path: [Point]) -> [Track.Knot] {
            var marks = [0.0]
            for (a, b) in zip(path, path.dropFirst()) { marks.append(marks[marks.count - 1] + length(a, b)) }
            let total = marks[marks.count - 1]
            guard total > 0 else { return [.init(t: 0, p: path[0])] }

            // Short hops are quick, long detours take longer.
            let time = leg * min(max(total / max(reach, 1), 0.5), 1.5)
            let stops = (0...Self.easeSteps).map { ease(Double($0) / Double(Self.easeSteps)) } + marks.map { $0 / total }
            return Set(stops).sorted().map { s in
                .init(t: unease(s) * time, p: point(on: path, marks, at: s * total))
            }
        }

        private func point(on path: [Point], _ marks: [Double], at d: Double) -> Point {
            guard let next = marks.firstIndex(where: { $0 >= d }), next > 0 else { return path[0] }
            let u = (d - marks[next - 1]) / max(marks[next] - marks[next - 1], .ulpOfOne)
            let (a, b) = (path[next - 1], path[next])
            return u >= 1 ? b : Point(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u)
        }

        private func ease(_ t: Double) -> Double { t < 0.5 ? 2 * t * t : 1 - 2 * (1 - t) * (1 - t) }
        private func unease(_ s: Double) -> Double { s < 0.5 ? (s / 2).squareRoot() : 1 - ((1 - s) / 2).squareRoot() }

        // Both fly straight between knots, so one seen from the other does too.
        private func collide(_ a: Track, _ aSize: Rect, _ b: Track, _ bSize: Rect, from start: Double) -> Bool {
            let zone = shadow(of: Rect(x: 0, y: 0, w: bSize.w, h: bSize.h), for: aSize)
            var (m, n) = (0, 0)
            var t = start
            var last: Point?
            while true {
                let (p, q) = (a.origin(at: t, after: &m), b.origin(at: t, after: &n))
                let now = Point(x: p.x - q.x, y: p.y - q.y)
                if crosses(last ?? now, now, zone) { return true }
                last = now

                let next = min(m < a.knots.count ? a.knots[m].t : .infinity, n < b.knots.count ? b.knots[n].t : .infinity)
                guard next < .infinity else { return false }
                t = next
            }
        }

        private func length(_ a: Point, _ b: Point) -> Double { hypot(a.x - b.x, a.y - b.y) }

        private static func origin(_ r: Rect) -> Point { Point(x: r.x, y: r.y) }
    }
}
