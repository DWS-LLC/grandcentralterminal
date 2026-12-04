// Eases panes to new frames instead of popping them there.
//
//   run ──► tween (every tick, frames only) ──► land (final rects, per batch)
//
// Each pane flies on its own clock: a new target mid-flight bends from
// wherever the pane is now, and the pane drops out of its old batch.
// Panes started together land together. Terminals reflow once, on land:
// reflowing 120 times a second is just rude.

import AppKit
import Common

struct GlideStep {
    var id: PaneID
    var from: Rect
    var to: Rect
}

final class PaneGlide {
    private static let tickRate = 1.0 / 120.0
    private static let minDuration = 0.01

    private struct Flight {
        var from: Rect
        var to: Rect
        var started: Double
        var duration: Double
        var batch: Int
    }

    private struct Batch {
        var flying: Set<PaneID>
        var landed: [PaneRect]
        var land: ([PaneRect]) -> Void
    }

    // Every tick: where each flying pane is now.
    var tween: (([PaneRect]) -> Void)?

    private var timer: Timer?
    private var flights = [PaneID: Flight]()
    private var batches = [Int: Batch]()
    private var nextBatch = 0

    // Where a flying pane is headed; nil when it sits still.
    func target(of id: PaneID) -> Rect? { flights[id]?.to }

    // `land` gets the batch's final rects once its last pane arrives.
    // A pane retargeted elsewhere first is left out of it.
    func run(_ steps: [GlideStep], duration: Double,
             land: @escaping ([PaneRect]) -> Void) {
        guard !steps.isEmpty else { return }

        let key = nextBatch
        nextBatch += 1
        batches[key] = Batch(flying: Set(steps.map(\.id)), landed: [], land: land)

        let now = CACurrentMediaTime()
        let secs = max(duration, Self.minDuration)
        for s in steps {
            leave(s.id)
            flights[s.id] = Flight(from: s.from, to: s.to, started: now,
                                   duration: secs, batch: key)
        }
        start()
    }

    // Jump everything to the end now. Anything that reads pane frames to
    // start a drag calls it first and trusts what it sees.
    func finish() {
        for id in Array(flights.keys) {
            arrive(id)
        }
        stopIfIdle()
    }

    private func start() {
        guard timer == nil else { return }

        let t = Timer(timeInterval: Self.tickRate, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopIfIdle() {
        guard flights.isEmpty else { return }

        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        let now = CACurrentMediaTime()
        var frames = [PaneRect]()
        var done = [PaneID]()
        for (id, f) in flights {
            let t = min((now - f.started) / f.duration, 1)
            if t >= 1 {
                done.append(id)
                continue
            }

            let ease = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
            frames.append(PaneRect(id: id, rect: Self.lerp(f.from, f.to, ease)))
        }

        if !frames.isEmpty { tween?(frames) }
        for id in done {
            arrive(id)
        }
        stopIfIdle()
    }

    private func arrive(_ id: PaneID) {
        guard let f = flights.removeValue(forKey: id),
              var b = batches[f.batch] else { return }

        b.flying.remove(id)
        b.landed.append(PaneRect(id: id, rect: f.to))
        settle(f.batch, b)
    }

    // Retargeted: out of its batch without landing there.
    private func leave(_ id: PaneID) {
        guard let f = flights.removeValue(forKey: id),
              var b = batches[f.batch] else { return }

        b.flying.remove(id)
        settle(f.batch, b)
    }

    private func settle(_ key: Int, _ b: Batch) {
        guard b.flying.isEmpty else {
            batches[key] = b
            return
        }

        batches.removeValue(forKey: key)
        if !b.landed.isEmpty { b.land(b.landed) }
    }

    private static func lerp(_ a: Rect, _ b: Rect, _ t: Double) -> Rect {
        Rect(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t,
             w: a.w + (b.w - a.w) * t, h: a.h + (b.h - a.h) * t)
    }
}
