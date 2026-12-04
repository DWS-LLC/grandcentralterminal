// `gctd stats`: this machine at a glance, redrawn in place. Sized for a HUD
// (the stock `stats` plugin opens one per host), fine in any pane.
//
//   challenger · up 3d 4h · load 2.10 1.84
//
//   cpu  ██████░░░░░░░░░░░░░░  31%
//        ▁▂▃▅▇▅▃▂▁▁▂▃▄▅▆▅▄▃▂▂▁   the last minutes
//   core ▂▅▇▃▁▁▂▃▁▁▂▂            one bar per core
//   mem  ████████████░░░░░░░░  24.1/32G
//   swap ░░░░░░░░░░░░░░░░░░░░  0.0/2.0G
//   gpu  ██░░░░░░░░░░░░░░░░░░  9%
//
// --once prints one plain line instead, for scripts and agents.

import Foundation

private let statsUsage = "stats [--once]"
private let refreshSeconds = 2.0
private let firstFrameSeconds = 0.5
private let onceGapSeconds = 1.0
private let figureWidth = 10
private let minBar = 4
private let gib = Double(1 << 30)

func runStats(_ rest: [String]) -> Never {
    if rest == ["--once"] {
        printOnce()
    }
    guard rest.isEmpty else { bad(statsUsage) }

    let view = StatsView()
    LiveScreen().run(first: firstFrameSeconds, every: refreshSeconds) { _ in view.frame() }
}

private func printOnce() -> Never {
    let stats = SysStats()
    _ = stats.sample()
    Thread.sleep(forTimeInterval: onceGapSeconds)
    let s = stats.sample()

    var parts = ["cpu \(Draw.percent(s.cpu))", "mem \(gigs(s.memUsed, s.memTotal))"]
    if s.swapTotal > 0 {
        parts.append("swap \(gigs(s.swapUsed, s.swapTotal))")
    }
    if let g = s.gpu {
        parts.append("gpu \(Draw.percent(g))")
    }
    if !s.load.isEmpty {
        parts.append("load " + s.load.map { String(format: "%.2f", $0) }.joined(separator: " "))
    }
    print(parts.joined(separator: " · "))
    exit(0)
}

private final class StatsView {
    private let stats = SysStats()
    private var cpuHistory = [Double]()
    private var gpuHistory = [Double]()

    init() {
        // CPU is a rate: the first frame needs ticks to compare against.
        _ = stats.sample()
    }

    func frame() -> [String] {
        let cols = Draw.size().cols
        let barWidth = max(minBar, cols - Draw.labelWidth - figureWidth - 2)
        let sparkWidth = cols - Draw.labelWidth - 1
        let s = stats.sample()
        remember(s.cpu, in: &cpuHistory, width: sparkWidth)
        if let g = s.gpu {
            remember(g, in: &gpuHistory, width: sparkWidth)
        }

        var lines = [header(s), ""]
        lines.append(Draw.row("cpu", Draw.bar(s.cpu, barWidth), Draw.percent(s.cpu), level: s.cpu))
        lines.append(Draw.pad("") + Draw.spark(cpuHistory))
        lines.append(Draw.pad("core") + s.cores.map { Draw.colored(String(Draw.tick($0)), level: $0) }.joined())
        lines.append("")

        let mem = fraction(s.memUsed, s.memTotal)
        lines.append(Draw.row("mem", Draw.bar(mem, barWidth), gigs(s.memUsed, s.memTotal), level: mem))
        if s.swapTotal > 0 {
            let swap = fraction(s.swapUsed, s.swapTotal)
            lines.append(Draw.row("swap", Draw.bar(swap, barWidth), gigs(s.swapUsed, s.swapTotal), level: swap))
        }
        lines.append("")
        return lines + gpuRows(s, barWidth: barWidth)
    }

    private func gpuRows(_ s: Sample, barWidth: Int) -> [String] {
        guard let g = s.gpu else {
            return [Draw.pad("gpu") + Draw.paint("none we can read", .dim)]
        }

        var out = [Draw.row("gpu", Draw.bar(g, barWidth), Draw.percent(g), level: g), Draw.pad("") + Draw.spark(gpuHistory)]
        if let used = s.gpuMemUsed, let total = s.gpuMemTotal, total > 0 {
            let share = fraction(used, total)
            out.append(Draw.row("vram", Draw.bar(share, barWidth), gigs(used, total), level: share))
        }
        return out
    }

    private func header(_ s: Sample) -> String {
        var parts = [Draw.paint(Draw.hostName(), .bold), "up " + Draw.span(s.uptime)]
        if s.load.count >= 2 {
            parts.append("load " + s.load.prefix(2).map { String(format: "%.2f", $0) }.joined(separator: " "))
        }
        return parts.joined(separator: Draw.paint(" · ", .dim))
    }

    private func remember(_ v: Double, in history: inout [Double], width: Int) {
        history.append(v)
        let keep = max(1, width)
        if history.count > keep {
            history.removeFirst(history.count - keep)
        }
    }
}

private func fraction(_ used: UInt64, _ total: UInt64) -> Double {
    total == 0 ? 0 : Double(used) / Double(total)
}

private func gigs(_ used: UInt64, _ total: UInt64) -> String {
    String(format: "%.1f/%.0fG", Double(used) / gib, Double(total) / gib)
}
