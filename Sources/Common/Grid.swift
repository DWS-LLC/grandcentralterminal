// Terminal cells <-> pane points. Cell size follows the font, which only
// the canvas knows: it measures a surface and pushes the result to the
// daemon (LayoutPolicy), the daemon hands it to the CLI (Welcome). So the
// CLI can size panes in cells, and everyone agrees on the smallest pane.
//
//   ┌──────────────────────┐ ┐
//   │ titlebar             │ │ chromeH: titlebar + bottom border
//   ├──────────────────────┤ ┘
//   │  cols × cellW        │
//   │  rows × cellH        │
//   └──────────────────────┘
//    chromeW: left + right border
//
// Pure math, no AppKit: runs in the CLI and the daemon.

import Foundation

public struct CellMetrics: Codable, Sendable, Equatable {
    public var cellW: Double
    public var cellH: Double
    public var chromeW: Double
    public var chromeH: Double

    // No pane, HUDs included, is smaller than this many cells.
    public static let minCols = 20
    public static let minRows = 20

    // Before any canvas reports: the default font and theme, roughly.
    public static let fallback = CellMetrics(cellW: 8, cellH: 17, chromeW: 8, chromeH: 39)

    public init(cellW: Double, cellH: Double, chromeW: Double, chromeH: Double) {
        self.cellW = cellW; self.cellH = cellH
        self.chromeW = chromeW; self.chromeH = chromeH
    }

    public func frame(cols: Int, rows: Int) -> Extent {
        Extent(w: Double(cols) * cellW + chromeW, h: Double(rows) * cellH + chromeH)
    }

    // The grid that fits `e`: 120x30pt is 14x0 cells, all titlebar.
    public func grid(of e: Extent) -> (cols: Int, rows: Int) {
        (Int(max(0, (e.w - chromeW) / cellW)), Int(max(0, (e.h - chromeH) / cellH)))
    }

    public var floor: Extent { frame(cols: Self.minCols, rows: Self.minRows) }

    // Points shy of a cell's worth round off, so a pane sized from this very
    // floor is never refused over float noise.
    private static let slack = 0.5

    public func fits(_ e: Extent) -> Bool {
        e.w + Self.slack >= floor.w && e.h + Self.slack >= floor.h
    }

    // `r` grown to the floor, its origin kept.
    public func floored(_ r: Rect) -> Rect {
        let f = floor
        return Rect(x: r.x, y: r.y, w: max(r.w, f.w), h: max(r.h, f.h))
    }
}

// What a pane is for decides its size, in cells. Agents think in cells;
// points are where they went wrong (size=120,30 meant cols,rows).
public enum Job: String, CaseIterable, Sendable {
    case agent      // a subagent: the user follows its log
    case log        // tail -f, wide lines
    case server     // a dev server
    case progress   // a wide progress bar
    case column     // a tall, narrow monitor column

    public var cells: (cols: Int, rows: Int) {
        switch self {
        case .agent: (100, 50)
        case .log: (160, 40)
        case .server: (100, 30)
        case .progress: (100, 20)
        case .column: (40, 80)
        }
    }
}

public enum GridError: Error, Equatable {
    case malformed
}

public enum Grid {
    // "100,50": cols,rows, whole and positive.
    public static func cells(_ raw: String) throws -> (cols: Int, rows: Int) {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let cols = Int(parts[0]), let rows = Int(parts[1]),
              cols > 0, rows > 0 else { throw GridError.malformed }

        return (cols, rows)
    }
}
