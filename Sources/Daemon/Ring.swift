// Bounded byte ring for pane scrollback replay on attach.
// Keeps the newest `cap` bytes; replay emits in stream order.
//
// Chunked: appends don't move retained bytes. Scan each evicted byte
// once to recover the input modes in force at the start of the ring.
// Self-locked: appends run on the pane reader thread, snapshots on the
// server thread.

import Foundation

final class Ring {
    private let cap: Int
    private var chunks = [Data]()
    private var total = 0
    private var headModes = ReplayModes()
    private(set) var dropped: UInt64 = 0  // bytes evicted from the front
    private let lock = NSLock()

    init(cap: Int) {
        self.cap = max(1, cap)
    }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        chunks.append(data)
        total += data.count
        guard total > cap else { return }
        var drop = total - cap
        dropped += UInt64(drop)
        while drop > 0, !chunks.isEmpty {
            let n = chunks[0].count
            headModes.consume(chunks[0].prefix(min(drop, n)))
            if n <= drop {
                drop -= n
                total -= n
                chunks.removeFirst()
            } else {
                // Partial head trim: one bounded copy of the survivor.
                chunks[0] = Data(chunks[0].dropFirst(drop))
                total -= drop
                drop = 0
            }
        }
    }

    // A fresh terminal needs the modes set before the oldest retained
    // byte. Inspection (gctd dump) always gets the exact retained bytes.
    func snapshot(forReplay: Bool = false) -> Data {
        lock.lock()
        defer { lock.unlock() }
        var out = forReplay ? headModes.prefix(before: chunks) : Data()
        out.reserveCapacity(out.count + total)
        for c in chunks { out.append(c) }
        return out
    }

    // Forget everything retained (a proxy pane re-syncing from its peer's ring).
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        chunks.removeAll()
        total = 0
        headModes = ReplayModes()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return total
    }
}
