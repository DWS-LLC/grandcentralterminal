// Which panes belong together, for the whole canvas at once.
//
//   panes ──► units ──► seeds ──► adopt strays ──► families
//
//   unit     a loose pane, or a whole group (never split)
//   seed     units in one checkout: /work/api is an island, /work/ui another
//   stray    a pane in no project (a shell in ~). Joins the island the
//            evidence points at: who opened it, what's on its screen, where
//            your focus goes, where it sits. No clear winner: stays alone.
//   family   inside an island, an agent and the panes it opened
//
//   ┌ api ───────────────────┐   ┌ ui ─────────┐
//   │ claude  build   server │   │ codex  vite │
//   │ codex   tests          │   └─────────────┘
//   └────────────────────────┘
//
// WorkspaceScope answers "what goes with THIS pane" and says no by default.
// This splits everything, so every pane lands somewhere.

import Foundation

public struct IslandPane: Sendable {
    public var meta: PaneMeta    // rect = the live frame
    public var signals: WorkspaceScope.Signals
    public var group: GroupID?

    public init(_ meta: PaneMeta, signals: WorkspaceScope.Signals = .init(), group: GroupID? = nil) {
        self.meta = meta
        self.signals = signals
        self.group = group
    }
}

/// Indices are into the panes given to `IslandMap.chart`.
public struct Island: Sendable {
    /// Panes placed as one block: a loose pane, or a group's members.
    public typealias Unit = [Int]

    public var name: String
    public var families: [[Unit]]     // lead first in each
    public var adopted: [Int: String] // stray pane -> why it's here

    public var panes: [Int] { families.flatMap { $0.flatMap { $0 } } }
}

public struct IslandChart: Sendable {
    public var islands: [Island]
    public var bonds: [[Double]]      // [a][b]: how much a and b want to be neighbors
}

public enum IslandMap {
    /// Pass panes in a stable order (by id): it breaks ties.
    public static func chart(_ panes: [IslandPane], focusTrail: [PaneID] = []) -> IslandChart {
        let facts = Facts(panes, focusTrail: focusTrail)
        var drafts = seeds(facts)
        adopt(&drafts, facts)

        let islands = drafts.map { draft in
            Island(name: name(draft, facts), families: families(draft.units, facts), adopted: draft.adopted)
        }
        return IslandChart(islands: islands, bonds: bonds(drafts, facts))
    }

    // MARK: Evidence

    // One reason a stray belongs to an island. Each counts once, so ten
    // panes of the same project don't outvote the one that opened it.
    private enum Evidence: CaseIterable {
        case openedHere, sameTask, onScreen, sharedResource, siblings, opener, pairedInput, openedTogether, nearby

        var weight: Int {
            switch self {
            case .openedHere, .sameTask: 4
            case .onScreen, .sharedResource, .siblings: 3
            case .opener: 2
            case .pairedInput, .openedTogether, .nearby: 1
            }
        }

        var title: String {
            switch self {
            case .openedHere: "opened from here"
            case .sameTask: "same task"
            case .onScreen: "project path on screen"
            case .sharedResource: "shared port or service"
            case .siblings: "same opener"
            case .opener: "opened a pane here"
            case .pairedInput: "typed in together"
            case .openedTogether: "opened together"
            case .nearby: "nearby"
            }
        }
    }

    private static let adoptScore = 4      // one strong reason, or a few weak ones
    private static let adoptMargin = 2     // lead over the runner-up
    private static let tripCap = 3         // focus switches that count
    private static let pairedWindow = 60.0 // seconds between inputs
    private static let openedWindow = 20.0 // seconds between opens
    // Gap, in typical pane heights. Between IslandLayout's family and island
    // gaps: else arranging makes strangers "nearby" and the next run differs.
    private static let nearbyRatio = 0.2
    private static let familyScore = 2

    // MARK: Facts

    // Everything read off the panes once.
    private struct Facts {
        let panes: [IslandPane]
        let index: [PaneID: Int]
        let places: [Place?]
        let tasks: [String?]
        let reach: Double     // how close counts as nearby
        private var trips = [Pair: Int]()
        private var privates = [Pair: Int]()

        struct Pair: Hashable {
            let a: Int, b: Int
            init(_ x: Int, _ y: Int) { (a, b) = (min(x, y), max(x, y)) }
        }

        init(_ panes: [IslandPane], focusTrail: [PaneID]) {
            self.panes = panes
            index = Dictionary(panes.enumerated().map { ($1.meta.id, $0) }, uniquingKeysWith: { a, _ in a })
            places = Place.resolve(panes.map(\.meta))
            reach = IslandMap.nearbyRatio
                * (ArrangeEngine.median(panes.map { ArrangeSize(w: $0.meta.rect.w, h: $0.meta.rect.h) })?.h ?? 0)
            tasks = panes.map { WorkspaceScope.task(of: $0.meta, reported: $0.signals.task) }

            for (from, to) in zip(focusTrail, focusTrail.dropFirst()) {
                guard let a = index[from], let b = index[to], a != b else { continue }
                trips[Pair(a, b), default: 0] += 1
            }

            // A port two panes show ties them; one that five show is noise.
            var users = [String: [Int]]()
            for (i, pane) in panes.enumerated() {
                for resource in pane.signals.resources {
                    users["\(pane.meta.host) \(resource)", default: []].append(i)
                }
            }
            for pair in users.values where pair.count == 2 {
                privates[Pair(pair[0], pair[1]), default: 0] += 1
            }
        }

        func parent(_ i: Int) -> Int? {
            panes[i].meta.parent.flatMap { index[$0] }.flatMap { $0 == i ? nil : $0 }
        }

        // The pane that opened both is gone; its id still ties them.
        func orphans(_ a: Int, _ b: Int) -> Bool {
            guard let parent = panes[a].meta.parent else { return false }
            return parent == panes[b].meta.parent && index[parent] == nil
        }

        func trips(_ xs: [Int], _ ys: [Int]) -> Int {
            let total = xs.reduce(0) { sum, x in sum + ys.reduce(0) { $0 + (trips[Pair(x, $1)] ?? 0) } }
            return min(total, IslandMap.tripCap)
        }

        func sharesResource(_ a: Int, _ b: Int) -> Bool { privates[Pair(a, b)] != nil }

        func sameTask(_ a: Int, _ b: Int) -> Bool { tasks[a] != nil && tasks[a] == tasks[b] }

        func shows(_ i: Int, _ place: Place) -> Bool {
            guard panes[i].meta.host == place.host else { return false }
            return panes[i].signals.resources.contains { WorkspaceResources.path($0, isIn: place.root) }
        }
    }

    // MARK: Place

    // The directory a pane works in: its repo, else a cwd that says something.
    struct Place: Hashable {
        var host: String
        var root: String

        var name: String { root.split(separator: "/").last.map(String.init) ?? root }

        private static let vague: Set<String> = ["", "/", "/tmp", "/private/tmp", "/root", "/var/root"]
        private static let homeParents: Set<String> = ["Users", "home"]

        // ~ and /tmp hold everything, so they group nothing.
        private static func isVague(_ path: String) -> Bool {
            let parts = path.split(separator: "/")
            return vague.contains(path) || (parts.count == 2 && homeParents.contains(String(parts[0])))
        }

        static func resolve(_ panes: [PaneMeta]) -> [Place?] {
            let own = panes.map { pane -> Place? in
                if let repo = pane.repoRoot.map(trimmed), !isVague(repo) {
                    return Place(host: pane.host, root: repo)
                }
                let cwd = trimmed(pane.cwd)
                return isVague(cwd) ? nil : Place(host: pane.host, root: cwd)
            }

            // No repo: /data/run/logs belongs to a pane's /data/run.
            let known = Set(own.compactMap { $0 }).sorted { ($0.root.count, $0.root) < ($1.root.count, $1.root) }
            return zip(panes, own).map { pane, place in
                guard let place, pane.repoRoot == nil else { return place }
                return known.first { $0.host == place.host && place.root.hasPrefix($0.root + "/") } ?? place
            }
        }

        private static func trimmed(_ path: String) -> String {
            path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        }

        // "api" and "api-feat-x" (a worktree), or one repo on two machines.
        func isSibling(of other: Place) -> Bool {
            let (short, long) = name.count <= other.name.count ? (name, other.name) : (other.name, name)
            guard long.hasPrefix(short) else { return false }
            return long.dropFirst(short.count).first.map { "-_.".contains($0) } ?? true
        }
    }

    // MARK: Seeds

    private struct Draft {
        var units: [Island.Unit]
        var place: Place?
        var adopted = [Int: String]()

        var panes: [Int] { units.flatMap { $0 } }
        var isStray: Bool { place == nil && units.count == 1 }
    }

    private static func seeds(_ facts: Facts) -> [Draft] {
        var drafts = [Draft]()
        var at = [Place: Int]()
        for unit in units(facts) {
            let place = home(of: unit, facts)
            if let place, let i = at[place] {
                drafts[i].units.append(unit)
                continue
            }
            if let place { at[place] = drafts.count }
            drafts.append(Draft(units: [unit], place: place))
        }

        for i in drafts.indices where isLoneWorktree(drafts[i], facts) {
            drafts[i].place = nil
        }
        return drafts
    }

    private static func units(_ facts: Facts) -> [Island.Unit] {
        var units = [Island.Unit]()
        var at = [GroupID: Int]()
        for (i, pane) in facts.panes.enumerated() {
            if let group = pane.group, let u = at[group] {
                units[u].append(i)
                continue
            }
            if let group = pane.group { at[group] = units.count }
            units.append([i])
        }
        return units
    }

    // A group spanning projects belongs to none of them.
    private static func home(of unit: Island.Unit, _ facts: Facts) -> Place? {
        let places = Set(unit.map { facts.places[$0] })
        return places.count == 1 ? places.first ?? nil : nil
    }

    // A subagent alone in its worktree stays with the agent that opened it.
    // Once it has panes of its own there, it's an island.
    private static func isLoneWorktree(_ draft: Draft, _ facts: Facts) -> Bool {
        guard draft.panes.count == 1, let pane = draft.panes.first,
              facts.panes[pane].meta.worktree != nil, let parent = facts.parent(pane) else { return false }
        return facts.places[parent] != nil
    }

    // MARK: Adopt

    // Repeats because an adopted stray can bring the next one along: a shell
    // opened from a shell opened from an agent.
    private static func adopt(_ drafts: inout [Draft], _ facts: Facts) {
        while let match = nextMatch(drafts, facts) {
            let stray = drafts[match.stray]
            drafts[match.home].units += stray.units
            for pane in stray.panes { drafts[match.home].adopted[pane] = match.why }
            drafts.remove(at: match.stray)
        }
    }

    private static func nextMatch(_ drafts: [Draft], _ facts: Facts) -> (stray: Int, home: Int, why: String)? {
        for i in drafts.indices where drafts[i].isStray {
            let offers = drafts.indices.filter { $0 != i }.map { (home: $0, claim: weigh(drafts[i], drafts[$0], facts)) }
            guard let best = offers.max(by: { $0.claim.score < $1.claim.score }),
                  best.claim.score >= adoptScore else { continue }

            // Sitting next to a rival is no case against joining.
            let rival = offers.filter { $0.home != best.home }.map(\.claim.firm).max() ?? 0
            guard best.claim.score - rival >= adoptMargin else { continue }
            return (i, best.home, best.claim.why)
        }
        return nil
    }

    // `firm` is the score without where the pane happens to sit.
    private static func weigh(_ stray: Draft, _ home: Draft,
                              _ facts: Facts) -> (score: Int, firm: Int, why: String) {
        let found = Evidence.allCases.filter { kind in
            stray.panes.contains { holds(kind, $0, home, facts) }
        }
        let trips = facts.trips(stray.panes, home.panes)
        let why = found.map(\.title) + (trips > 0 ? ["focus switches"] : [])
        let score = found.reduce(trips) { $0 + $1.weight }
        let firm = found.contains(.nearby) ? score - Evidence.nearby.weight : score
        return (score, firm, why.joined(separator: ", "))
    }

    private static func holds(_ kind: Evidence, _ i: Int, _ home: Draft, _ facts: Facts) -> Bool {
        switch kind {
        case .openedHere: facts.parent(i).map(home.panes.contains) ?? false
        case .opener: home.panes.contains { facts.parent($0) == i }
        case .siblings: home.panes.contains { facts.orphans(i, $0) }
        case .sameTask: home.panes.contains { facts.sameTask(i, $0) }
        case .onScreen: home.place.map { facts.shows(i, $0) } ?? false
        case .sharedResource: home.panes.contains { facts.sharesResource(i, $0) }
        case .pairedInput: home.panes.contains { within(pairedWindow, \.lastInput, i, $0, facts) }
        case .openedTogether: home.panes.contains { within(openedWindow, \.openedAt, i, $0, facts) }
        case .nearby: home.panes.contains { gap(facts.panes[i].meta.rect, facts.panes[$0].meta.rect) <= facts.reach }
        }
    }

    private static func within(_ window: Double, _ clock: KeyPath<WorkspaceScope.Signals, Double?>,
                               _ a: Int, _ b: Int, _ facts: Facts) -> Bool {
        guard let x = facts.panes[a].signals[keyPath: clock],
              let y = facts.panes[b].signals[keyPath: clock] else { return false }
        return abs(x - y) <= window
    }

    private static func gap(_ a: Rect, _ b: Rect) -> Double {
        max(a.x - (b.x + b.w), b.x - (a.x + a.w), a.y - (b.y + b.h), b.y - (a.y + a.h))
    }

    // MARK: Families

    //   claude ─┬─ build        claude has panes under it, so it leads;
    //           └─ codex ── test   codex does too, so it leads its own.
    private static func families(_ units: [Island.Unit], _ facts: Facts) -> [[Island.Unit]] {
        let loose = Set(units.filter { $0.count == 1 }.map { $0[0] })
        let leads = Set(loose.compactMap { facts.parent($0) }).intersection(loose)

        var families = [[Island.Unit]]()
        var at = [Int: Int]()
        for unit in units where unit.count > 1 || leads.contains(unit[0]) {
            if unit.count == 1 { at[unit[0]] = families.count }
            families.append([unit])
        }

        var singles = [Int]()
        for i in loose.subtracting(leads).sorted() {
            guard let parent = facts.parent(i), let family = at[parent] else {
                singles.append(i)
                continue
            }
            families[family].append([i])
        }

        // Nobody here opened these: go where you use them, else alone.
        for i in singles {
            let scores = families.map { closeness(i, $0.flatMap { $0 }, facts) }
            guard let best = scores.max(), best >= familyScore, let family = scores.firstIndex(of: best),
                  families[family][0].count == 1 else {
                families.append([[i]])
                continue
            }
            families[family].append([i])
        }
        return families
    }

    private static func closeness(_ i: Int, _ family: [Int], _ facts: Facts) -> Int {
        let ties = family.contains { facts.sameTask(i, $0) || facts.sharesResource(i, $0) || facts.orphans(i, $0) }
        return facts.trips([i], family) + (ties ? familyScore : 0)
    }

    // MARK: Bonds

    private static let openedBond = 3.0
    private static let siblingBond = 4.0
    private static let resourceBond = 2.0

    private static func bonds(_ drafts: [Draft], _ facts: Facts) -> [[Double]] {
        drafts.indices.map { i in
            drafts.indices.map { j in i == j ? 0 : bond(drafts[i], drafts[j], facts) }
        }
    }

    private static func bond(_ a: Draft, _ b: Draft, _ facts: Facts) -> Double {
        let (xs, ys) = (a.panes, b.panes)
        var pull = Double(facts.trips(xs, ys))
        if let p = a.place, let q = b.place, p.isSibling(of: q) { pull += siblingBond }
        if xs.contains(where: { facts.parent($0).map(ys.contains) ?? false })
            || ys.contains(where: { facts.parent($0).map(xs.contains) ?? false }) { pull += openedBond }
        if xs.contains(where: { x in ys.contains { facts.sharesResource(x, $0) } }) { pull += resourceBond }
        return pull
    }

    private static func name(_ draft: Draft, _ facts: Facts) -> String {
        if let place = draft.place { return place.name }
        let first = facts.panes[draft.units[0][0]].meta
        return first.name ?? Place(host: first.host, root: first.cwd).name
    }
}
