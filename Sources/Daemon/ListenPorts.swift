// The TCP ports a pane's programs listen on: the pane's shell and everything
// it started, so `npm run dev` counts and the box's sshd doesn't.

import Foundation
import ProcInfo

enum ListenPorts {
    private static let maxProcesses = 16_384
    private static let maxPorts = 64

    /// One look at the process table for every root, by root pid.
    static func scan(_ roots: [pid_t]) -> [pid_t: [UInt16]] {
        var pids = [pid_t](repeating: 0, count: maxProcesses)
        var parents = pids
        let count = proc_parents(&pids, &parents, maxProcesses)

        var children = [pid_t: [pid_t]]()
        for i in 0..<count {
            children[parents[i], default: []].append(pids[i])
        }

        return Dictionary(roots.map { ($0, ports(under: $0, children)) }, uniquingKeysWith: { first, _ in first })
    }

    private static func ports(under root: pid_t, _ children: [pid_t: [pid_t]]) -> [UInt16] {
        var found = Set<UInt16>()
        var seen: Set<pid_t> = [root]
        var next = [root]
        while let pid = next.popLast() {
            var buf = [UInt16](repeating: 0, count: maxPorts)
            let count = proc_listen_ports(pid, &buf, maxPorts)
            found.formUnion(buf.prefix(count))

            // Pids get reused mid-scan: never walk one twice.
            next += (children[pid] ?? []).filter { seen.insert($0).inserted }
        }
        return found.sorted()
    }
}
