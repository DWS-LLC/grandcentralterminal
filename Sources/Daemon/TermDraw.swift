// Drawing for the live HUD views (`gctd stats`, `gctd quota`): bars,
// sparklines, color by level, and a screen that redraws in place.
//
//   cpu  ██████░░░░░░░░  31%     Draw.row("cpu", Draw.bar(0.31, 14), "31%", level: 0.31)
//        ▁▂▃▅▇▅▃▂▁▁▂▃        Draw.spark(history)

import Foundation

enum Draw {
    static let labelWidth = 5

    private static let full = "█"
    private static let empty = "░"
    private static let ticks = Array("▁▂▃▄▅▆▇█")
    private static let warmAt = 0.6
    private static let hotAt = 0.85
    private static let fallbackSize = (cols: 40, rows: 20)

    enum Color: String {
        case calm = "\u{1B}[32m"
        case warm = "\u{1B}[33m"
        case hot = "\u{1B}[31m"
        case dim = "\u{1B}[2m"
        case bold = "\u{1B}[1m"
        case reset = "\u{1B}[0m"
    }

    static func row(_ label: String, _ bar: String, _ figure: String, level: Double) -> String {
        pad(label) + colored(bar, level: level) + " " + figure
    }

    static func pad(_ label: String) -> String {
        label.padding(toLength: labelWidth, withPad: " ", startingAt: 0)
    }

    static func bar(_ f: Double, _ width: Int) -> String {
        let filled = Int((clamp(f) * Double(width)).rounded())
        return String(repeating: full, count: filled) + String(repeating: empty, count: width - filled)
    }

    static func spark(_ history: [Double]) -> String {
        history.map { colored(String(tick($0)), level: $0) }.joined()
    }

    static func tick(_ f: Double) -> Character {
        ticks[min(ticks.count - 1, Int(clamp(f) * Double(ticks.count - 1)))]
    }

    static func colored(_ text: String, level: Double) -> String {
        let c: Color = level >= hotAt ? .hot : level >= warmAt ? .warm : .calm
        return paint(text, c)
    }

    static func paint(_ text: String, _ c: Color) -> String {
        c.rawValue + text + Color.reset.rawValue
    }

    static func percent(_ f: Double) -> String {
        "\(Int((f * 100).rounded()))%"
    }

    // 3d 4h, 5h 12m, 42m.
    static func span(_ t: TimeInterval) -> String {
        let m = max(0, Int(t) / 60)
        let (d, h) = (m / 1440, m / 60 % 24)
        if d > 0 {
            return "\(d)d \(h)h"
        }
        return h > 0 ? "\(h)h \(m % 60)m" : "\(m)m"
    }

    static func hostName() -> String {
        var buf = [CChar](repeating: 0, count: 256)
        guard gethostname(&buf, buf.count - 1) == 0 else { return "?" }
        let name = String(cString: buf)
        return name.split(separator: ".").first.map(String.init) ?? name
    }

    static func size() -> (cols: Int, rows: Int) {
        var ws = winsize()
#if os(Linux)
        let ok = ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &ws) == 0
#else
        let ok = ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0
#endif
        guard ok, ws.ws_col > 0, ws.ws_row > 0 else { return fallbackSize }
        return (Int(ws.ws_col), Int(ws.ws_row))
    }

    private static func clamp(_ f: Double) -> Double {
        min(1, max(0, f.isFinite ? f : 0))
    }
}

/// The alternate screen, redrawn every `every` seconds by `frame` until a
/// signal ends it; the terminal gets its screen and cursor back either way.
final class LiveScreen {
    private static let enter = "\u{1B}[?1049h\u{1B}[?25l"
    private static let leave = "\u{1B}[?25h\u{1B}[?1049l"
    private static let home = "\u{1B}[H"
    private static let clearLine = "\u{1B}[K"
    private static let clearBelow = "\u{1B}[J"

    private var keep: [DispatchSourceSignal] = []
    private var timer: DispatchSourceTimer?

    func run(first: TimeInterval, every: TimeInterval, frame: @escaping (_ rows: Int) -> [String]) -> Never {
        fputs(Self.enter, stdout)

        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                fputs(Self.leave, stdout)
                fflush(stdout)
                exit(0)
            }
            src.resume()
            keep.append(src)
        }

        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + first, repeating: every)
        t.setEventHandler {
            let rows = Draw.size().rows
            let body = frame(rows).prefix(rows).map { $0 + Self.clearLine }.joined(separator: "\n")
            fputs(Self.home + body + Self.clearBelow, stdout)
            fflush(stdout)
        }
        t.resume()
        timer = t
        dispatchMain()
    }
}
