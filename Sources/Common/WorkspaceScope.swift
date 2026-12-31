// Workspace membership is inferred conservatively from independent signals.
// Explicit groups and floating panes are not part of the inference graph.
import Foundation

public enum WorkspaceScope {
    public struct Signals: Sendable {
        public var task: String?
        public var resources: Set<String>
        public var lastInput: Double?
        public var manuallyPlaced: Bool
        public var openedAt: Double?

        public init(task: String? = nil, resources: Set<String> = [], lastInput: Double? = nil,
                    manuallyPlaced: Bool = false, openedAt: Double? = nil) {
            self.task = task
            self.resources = resources
            self.lastInput = lastInput
            self.manuallyPlaced = manuallyPlaced
            self.openedAt = openedAt
        }
    }

    public struct Explanation: Sendable {
        public struct Link: Sendable {
            public let a: PaneID
            public let b: PaneID
            public let signals: [String]
        }

        public let members: Set<PaneID>
        public let links: [Link]
        public let excluded: [PaneID: String]
    }

    public static func explain(from focus: PaneID, panes: [PaneID: PaneMeta],
                               excluding grouped: Set<PaneID>, focusTrail: [PaneID],
                               signals: [PaneID: Signals] = [:], previous: [Set<PaneID>] = []) -> Explanation {
        let trace = Trace()
        let members = solve(from: focus, panes: panes, excluding: grouped, focusTrail: focusTrail,
                            signals: signals, previous: previous, trace: trace)
        var excluded = [PaneID: String]()
        for pane in panes.values where !members.contains(pane.id) {
            if grouped.contains(pane.id) { excluded[pane.id] = "Explicit group" }
            else if pane.floating { excluded[pane.id] = "Floating pane" }
            else { excluded[pane.id] = trace.excluded[pane.id] ?? (members.isEmpty
                ? "No eligible focused pane" : Rejection.noEvidence.rawValue) }
        }
        return Explanation(members: members, links: trace.links, excluded: excluded)
    }

    public static func infer(from focus: PaneID, panes: [PaneID: PaneMeta],
                             excluding grouped: Set<PaneID>, focusTrail: [PaneID],
                             signals: [PaneID: Signals] = [:], previous: [Set<PaneID>] = []) -> Set<PaneID> {
        solve(from: focus, panes: panes, excluding: grouped, focusTrail: focusTrail,
              signals: signals, previous: previous, trace: nil)
    }

    private static func solve(from focus: PaneID, panes: [PaneID: PaneMeta], excluding grouped: Set<PaneID>,
                              focusTrail: [PaneID], signals: [PaneID: Signals], previous: [Set<PaneID>],
                              trace: Trace?) -> Set<PaneID> {
        guard let seed = panes[focus], !seed.floating, !grouped.contains(focus) else { return [] }

        var history = [PaneID: Set<Int>]()
        for (index, workspace) in previous.enumerated() {
            for id in workspace { history[id, default: []].insert(index) }
        }
        let projectAliases = checkoutAliases(panes: panes, excluding: grouped)
        let nodes = panes.values.filter { !$0.floating && !grouped.contains($0.id) }
            .map { Node($0, signals: signals[$0.id] ?? Signals(), history: history[$0.id] ?? [],
                        projectAliases: projectAliases) }
            .sorted { $0.order < $1.order }
        guard let focusIndex = nodes.firstIndex(where: { $0.pane.id == focus }) else { return [] }

        var visits = [PaneID: [PaneID: Int]]()
        for (from, to) in zip(focusTrail, focusTrail.dropFirst()) where from != to {
            visits[from, default: [:]][to, default: 0] += 1
        }
        var resourceUses = [String: [String: Int]]()
        var newestInput: Double?
        for node in nodes {
            for resource in node.signals.resources {
                resourceUses[node.pane.host, default: [:]][resource, default: 0] += 1
            }
            if let input = node.liveInput { newestInput = max(newestInput ?? input, input) }
        }

        var edges = [Edge]()
        var taskChoices = [Int: [String: Int]]()
        for i in nodes.indices {
            let a = nodes[i]
            for j in (i + 1)..<nodes.count {
                let b = nodes[j]
                let origin = origin(a.pane, b.pane, panes: panes, grouped: grouped)
                let retained = !a.history.isDisjoint(with: b.history)
                let sameTask = a.task != nil && a.task == b.task
                let roundTrips = min(visits[a.pane.id]?[b.pane.id] ?? 0, visits[b.pane.id]?[a.pane.id] ?? 0)
                guard retained || origin != .none || sameTask || roundTrips > 1 else { continue }
                let aResources = a.signals.resources, bResources = b.signals.resources
                let privateResource = a.pane.host == b.pane.host && aResources.contains { resource in
                    resourceUses[a.pane.host]?[resource] == 2 && bResources.contains(resource)
                }
                let edge = affinity(a, b, indices: (i, j), origin: origin, retained: retained, sameTask: sameTask,
                                    roundTrips: roundTrips, privateResource: privateResource, newestInput: newestInput,
                                    trace: trace)
                guard edge.retained || edge.strength != nil else { continue }
                edges.append(edge)
                if let strength = edge.strength {
                    if a.task == nil, let label = b.task {
                        taskChoices[i, default: [:]][label] = max(taskChoices[i]?[label] ?? 0, strength)
                    }
                    if b.task == nil, let label = a.task {
                        taskChoices[j, default: [:]][label] = max(taskChoices[j]?[label] ?? 0, strength)
                    }
                }
            }
        }

        let clusters = nodes.indices.map { Cluster(index: $0, node: nodes[$0]) }
        var owner = Array(nodes.indices)
        func join(_ edge: Edge, retaining: Bool) {
            let ai = owner[edge.a], bi = owner[edge.b]
            guard ai != bi else { return }
            let a = clusters[ai], b = clusters[bi]
            // A previous workspace can keep members with fluctuating titles,
            // but overlapping snapshots don't justify a transitive merge.
            if retaining {
                guard !a.history.isDisjoint(with: b.history) else {
                    trace?.reject(edge.a, edge.b, .retainedOverlap, strength: edge.strength)
                    return
                }
            } else if !a.tasks.isEmpty && !b.tasks.isEmpty {
                guard a.tasks.isSubset(of: b.tasks) || b.tasks.isSubset(of: a.tasks) else {
                    trace?.reject(edge.a, edge.b, .clusterTasks, strength: edge.strength)
                    return
                }
            }
            // A generic pane cannot carry an established project across a
            // boundary. Only a verified pair can link two new project contexts.
            for ap in a.projects where !b.projects.contains(ap) {
                for bp in b.projects where !a.projects.contains(bp) {
                    guard edge.bridgesProjects, nodes[edge.a].project == ap, nodes[edge.b].project == bp else {
                        trace?.reject(edge.a, edge.b, .clusterProjects, strength: edge.strength)
                        return
                    }
                }
            }
            let (keep, drop) = a.members.count >= b.members.count ? (ai, bi) : (bi, ai)
            for member in clusters[drop].members { owner[member] = keep }
            clusters[keep].absorb(clusters[drop])
            trace?.keep(edge, retaining: retaining)
        }

        // Strong evidence wins first. The node indices carry stable ID order,
        // not dictionary order or whichever member was focused for the call.
        edges.sort {
            if $0.strength != $1.strength { return ($0.strength ?? 0) > ($1.strength ?? 0) }
            return ($0.a, $0.b) < ($1.a, $1.b)
        }
        for edge in edges where edge.retained { join(edge, retaining: true) }
        for edge in edges where edge.strength != nil {
            if let choices = taskChoices[edge.a], let label = nodes[edge.b].task,
               !unambiguous(label, among: choices) {
                trace?.reject(edge.a, edge.b, .ambiguous, strength: edge.strength)
                continue
            }
            if let choices = taskChoices[edge.b], let label = nodes[edge.a].task,
               !unambiguous(label, among: choices) {
                trace?.reject(edge.a, edge.b, .ambiguous, strength: edge.strength)
                continue
            }
            join(edge, retaining: false)
        }
        let members = Set(clusters[owner[focusIndex]].members.map { nodes[$0].pane.id })
        trace?.finish(nodes: nodes, owner: owner, focus: focusIndex)
        return members
    }

    private enum Rejection: String {
        case noEvidence = "No reliable evidence"
        case projects = "Different projects"
        case tasks = "Different tasks"
        case distance = "Manual distance veto"
        case retainedOverlap = "Previous workspaces overlap without shared membership"
        case clusterTasks = "Workspace task conflict"
        case clusterProjects = "Workspace project conflict"
        case ambiguous = "Ambiguous competing tasks"

        var priority: Int {
            switch self {
            case .noEvidence: 0
            case .projects, .tasks: 1
            case .distance: 2
            case .retainedOverlap, .clusterTasks, .clusterProjects, .ambiguous: 3
            }
        }
    }

    private final class Trace {
        struct Pair: Hashable { let a: Int; let b: Int }
        var evidence = [Pair: [String]]()
        var joins = [(Pair, Bool)]()
        var rejections = [(Pair, Rejection, Int)]()
        var links = [Explanation.Link]()
        var excluded = [PaneID: String]()

        func reject(_ a: Int, _ b: Int, _ reason: Rejection, strength: Int? = nil) {
            rejections.append((Pair(a: a, b: b), reason, strength ?? 0))
        }

        func keep(_ edge: Edge, retaining: Bool) {
            joins.append((Pair(a: edge.a, b: edge.b), retaining))
        }

        func finish(nodes: [Node], owner: [Int], focus: Int) {
            let component = owner[focus]
            for (pair, retained) in joins where owner[pair.a] == component {
                let signals = retained ? ["Retained previous membership"] : evidence[pair] ?? []
                links.append(.init(a: nodes[pair.a].pane.id, b: nodes[pair.b].pane.id, signals: signals))
            }
            var best = [Int: (Int, Int, Bool)]()
            for (pair, reason, strength) in rejections {
                let aIn = owner[pair.a] == component, bIn = owner[pair.b] == component
                guard aIn != bIn else { continue }
                let outside = aIn ? pair.b : pair.a
                let rank = (reason.priority, strength, pair.a == focus || pair.b == focus)
                if let old = best[outside],
                   (rank.0, rank.1, rank.2 ? 1 : 0) <= (old.0, old.1, old.2 ? 1 : 0) { continue }
                best[outside] = rank
                excluded[nodes[outside].pane.id] = reason.rawValue
            }
        }
    }

    private struct Project: Hashable {
        var host: String
        var root: String

        init?(_ pane: PaneMeta) {
            guard let root = pane.repoRoot, !root.isEmpty else { return nil }
            self.host = pane.host
            self.root = root
        }
    }

    private struct Node {
        var pane: PaneMeta
        var order: String
        var signals: Signals
        var history: Set<Int>
        var task: String?
        var project: Project?
        var path: String
        var pathPrefix: String
        var hasCommand: Bool

        init(_ pane: PaneMeta, signals: Signals, history: Set<Int>, projectAliases: [Project: Project]) {
            self.pane = pane
            order = pane.id.description
            self.signals = signals
            self.history = history
            task = WorkspaceScope.task(of: pane, reported: signals.task)
            let checkout = Project(pane)
            project = checkout.map { projectAliases[$0] ?? $0 }
            let rawPath = checkout?.root ?? pane.cwd
            path = rawPath.hasSuffix("/") ? String(rawPath.dropLast()) : rawPath
            pathPrefix = path.isEmpty ? "" : path + "/"
            hasCommand = task == nil && pane.exe != nil && AutoName.parts(
                .init(id: pane.id, cwd: "", proc: pane.proc), home: "").program != nil
        }

        var liveInput: Double? { pane.exited || pane.offline ? nil : signals.lastInput }
    }

    private final class Cluster {
        var members: [Int]
        var tasks: Set<String>
        var history: Set<Int>
        var projects: Set<Project>

        init(index: Int, node: Node) {
            members = [index]
            tasks = node.task.map { [$0] } ?? []
            history = node.history
            projects = node.project.map { [$0] } ?? []
        }

        func absorb(_ other: Cluster) {
            members.append(contentsOf: other.members)
            tasks.formUnion(other.tasks)
            history.formIntersection(other.history)
            projects.formUnion(other.projects)
            other.members.removeAll()
        }
    }

    private enum Origin: Int {
        case none = 0, siblings = 4, spawn = 6
    }

    private struct Edge {
        var a: Int
        var b: Int
        var retained: Bool
        var bridgesProjects: Bool
        var strength: Int?
    }

    private static func origin(_ a: PaneMeta, _ b: PaneMeta, panes: [PaneID: PaneMeta],
                               grouped: Set<PaneID>) -> Origin {
        if a.parent == b.id || b.parent == a.id { return .spawn }
        if let parent = a.parent, b.parent == parent, !grouped.contains(parent),
           panes[parent] == nil || panes[parent]?.exited == true { return .siblings }
        return .none
    }

    private static let genericTasks: Set<String> = [
        "agent", "terminal", "shell", "untitled", "new chat", "new session",
        "claude", "claude code", "codex", "openai codex", "opencode", "cursor", "cursor agent",
        "aider", "gemini", "gemini cli", "amp", "goose", "crush", "droid",
    ]

    // What an agent pane is working on; nil for shells and generic titles.
    static func task(of pane: PaneMeta, reported: String?) -> String? {
        normalizedTask(reported ?? AutoName.agentTask(proc: pane.proc, title: pane.title))
    }

    private static func normalizedTask(_ title: String?) -> String? {
        guard let title else { return nil }
        let label = title.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
        return label.isEmpty || genericTasks.contains(label) ? nil : label
    }

    // The wire has a worktree branch, not Git's common directory. Require
    // both an actual launch edge and compatible checkout names to interpret
    // different paths as one project. Conflicting origins remain distinct.
    private static func checkoutAliases(panes: [PaneID: PaneMeta], excluding grouped: Set<PaneID>) -> [Project: Project] {
        var aliases = [Project: Project]()
        var ambiguous = Set<Project>()
        for pane in panes.values where !pane.floating && !grouped.contains(pane.id) {
            guard let parentID = pane.parent, !grouped.contains(parentID), let parent = panes[parentID], !parent.floating,
                  pane.host == parent.host, let x = Project(pane), let y = Project(parent), x != y else { continue }
            let (tree, main): (Project, Project)
            if pane.worktree != nil && parent.worktree == nil { (tree, main) = (x, y) }
            else if pane.worktree == nil && parent.worktree != nil { (tree, main) = (y, x) }
            else { continue }
            guard let name = main.root.split(separator: "/").last,
                  let checkout = tree.root.split(separator: "/").last, checkout.hasPrefix(name),
                  checkout == name || checkout.dropFirst(name.count).first.map({ "-_.".contains($0) }) == true
            else { continue }
            if let existing = aliases[tree], existing != main { ambiguous.insert(tree) }
            aliases[tree] = main
        }
        for project in ambiguous { aliases.removeValue(forKey: project) }
        return aliases
    }

    private static func affinity(_ a: Node, _ b: Node, indices: (Int, Int), origin: Origin, retained: Bool,
                                 sameTask: Bool, roundTrips: Int, privateResource: Bool, newestInput: Double?,
                                 trace: Trace?) -> Edge {
        let sameHost = a.pane.host == b.pane.host
        let sameProject = a.project != nil && a.project == b.project
        let differentProjects = a.project != nil && b.project != nil && a.project != b.project
        let closePaths = sameHost && !a.path.isEmpty && !b.path.isEmpty
            && (a.path == b.path || a.path.hasPrefix(b.pathPrefix) || b.path.hasPrefix(a.pathPrefix))
        let switched = roundTrips > 0, switchedRepeatedly = roundTrips > 1
        var pairedInput = false
        if let x = a.liveInput, let y = b.liveInput, let newestInput {
            pairedInput = abs(x - y) <= 60 && newestInput - min(x, y) <= 300
        }
        let sameCwd = sameHost && !a.pane.cwd.isEmpty && a.pane.cwd == b.pane.cwd
        let resourceAgreement = privateResource && switchedRepeatedly && (sameProject || sameCwd || pairedInput)
        // Without launch provenance, require two independent kinds of proof.
        let taskAgreement = sameTask && (switchedRepeatedly || (privateResource && (switched || pairedInput)))
        let rootAgreement = taskAgreement || resourceAgreement
        let remoteSpawn = !sameHost && origin == .spawn
        let bridgesProjects = remoteSpawn || (sameTask && switchedRepeatedly && (origin == .spawn || privateResource))
        var edge = Edge(a: indices.0, b: indices.1, retained: retained, bridgesProjects: bridgesProjects)
        guard !differentProjects || bridgesProjects else {
            trace?.reject(indices.0, indices.1, .projects)
            return edge
        }
        guard a.task == nil || b.task == nil || sameTask else {
            trace?.reject(indices.0, indices.1, .tasks)
            return edge
        }
        if origin == .none {
            guard rootAgreement else { return edge }
        } else {
            guard sameProject || closePaths || remoteSpawn || sameTask || switched || (privateResource && pairedInput)
            else { return edge }
        }

        let x = a.pane.rect, y = b.pane.rect
        let gap = max(0, x.x - (y.x + y.w), y.x - (x.x + x.w), x.y - (y.y + y.h), y.y - (x.y + x.h))
        let scale = max(1, x.w, x.h, y.w, y.h)
        if (a.signals.manuallyPlaced || b.signals.manuallyPlaced) && gap > 2 * scale {
            guard rootAgreement || (origin != .none && (sameTask || switchedRepeatedly || (privateResource && pairedInput)))
            else {
                trace?.reject(indices.0, indices.1, .distance)
                return edge
            }
        }
        let openedTogether: Bool
        if let first = a.signals.openedAt, let second = b.signals.openedAt { openedTogether = abs(first - second) <= 20 }
        else { openedTogether = false }
        let complementary = ((a.task != nil && b.hasCommand) || (b.task != nil && a.hasCommand))
            && a.pane.exe != nil && b.pane.exe != nil && a.pane.exe != b.pane.exe

        // Geometry, opening bursts and command role break ties between
        // corroborated links; none can put an otherwise unqualified link in.
        var strength = 0
        var evidence: [String]? = trace == nil ? nil : []
        func score(_ weight: Int, _ label: String) {
            guard weight > 0 else { return }
            strength += weight
            evidence?.append("\(label) (+\(weight))")
        }
        score(origin.rawValue, origin == .spawn ? "Direct launch" : "Shared launcher")
        score(sameTask ? 8 : 0, "Matching task")
        score(sameProject ? 4 : closePaths ? 2 : 0, sameProject ? "Same project" : "Related paths")
        score(switchedRepeatedly ? 5 : switched ? 3 : 0,
              switchedRepeatedly ? "Repeated focus round trips" : "Focus round trip")
        score(privateResource ? 4 : 0, "Shared terminal resource hash")
        score(pairedInput ? 2 : 0, "Recent paired input")
        score(gap <= scale ? 1 : 0, "Nearby (ranking only)")
        score(openedTogether ? 1 : 0, "Opened together (ranking only)")
        score(complementary ? 1 : 0, "Complementary commands (ranking only)")
        if let evidence { trace?.evidence[.init(a: indices.0, b: indices.1)] = evidence }
        edge.strength = strength
        return edge
    }

    private static func unambiguous(_ task: String, among choices: [String: Int]) -> Bool {
        guard let strength = choices[task] else { return false }
        return !choices.contains { label, other in label != task && other >= strength - 3 }
    }
}
