// A TUI can run for hours after enabling mouse input just once. Track the
// screen and mouse modes of the evicted prefix, so a new terminal starts
// replay in the same state as a terminal that stayed connected.
import Foundation

struct ReplayModes {
    private var screen: Int?
    private var tracking: Int?
    private var format: Int?
    private var alternateScroll: Bool?

    // Keep only a possible RIS or DECSET/DECRST, even across PTY reads.
    private static let esc: UInt8 = 0x1b
    private static let limit = 64
    private var pending = [UInt8]()
    private var inString = false
    private var stringEscape = false

    mutating func consume(_ data: Data) {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for byte in bytes {
                if byte == Self.esc || !pending.isEmpty || inString {
                    _ = accept(byte)
                }
            }
        }
    }

    // Return true only for a complete reset or private mode sequence.
    private mutating func accept(_ byte: UInt8) -> Bool {
        if inString {
            // Skip OSC/DCS/SOS/PM/APC payloads, including escaped sequences.
            if byte == 7 || byte == 0x18 || byte == 0x1a || (stringEscape && byte == 0x5c) {
                inString = false
            }
            stringEscape = byte == Self.esc && !stringEscape
            return false
        }
        if byte == Self.esc {
            pending.removeAll(keepingCapacity: true)
        } else {
            switch pending.count {
            case 0: return false
            case 1:
                if byte == 0x63 { // ESC c (RIS)
                    self = ReplayModes()
                    return true
                }
                if byte != 0x5b { // [
                    inString = [0x5d, 0x50, 0x58, 0x5e, 0x5f].contains(byte)
                    pending.removeAll(keepingCapacity: true)
                    return false
                }
            case 2:
                guard byte == 0x3f else { // ?
                    pending.removeAll(keepingCapacity: true)
                    return false
                }
            default:
                if byte == 0x68 || byte == 0x6c { // h or l
                    apply(enabled: byte == 0x68)
                    pending.removeAll(keepingCapacity: true)
                    return true
                }
                guard pending.count < Self.limit, byte == 0x3b || (48...57).contains(byte) else {
                    pending.removeAll(keepingCapacity: true)
                    return false
                }
            }
        }
        pending.append(byte)
        return false
    }

    private mutating func apply(enabled: Bool) {
        // Only the last tracking protocol and encoding are effective.
        // E.g. Codex enables 1000, 1002, then 1003, with SGR coordinates.
        var code = 0
        for byte in pending.dropFirst(3) {
            if byte == 0x3b {
                set(code, enabled)
                code = 0
            } else {
                code = min(10000, code * 10 + Int(byte) - 48)
            }
        }
        set(code, enabled)
    }

    private mutating func set(_ code: Int, _ enabled: Bool) {
        switch code {
        case 47, 1047, 1049: screen = enabled ? code : nil
        case 9, 1000, 1002, 1003: tracking = enabled ? code : nil
        case 1005, 1006, 1015, 1016: format = enabled ? code : nil
        case 1007: alternateScroll = enabled
        default: break
        }
    }

    func prefix(before chunks: [Data]) -> Data {
        var out = Data()
        for code in [screen, tracking, format].compactMap({ $0 }) {
            out.append(contentsOf: "\u{1b}[?\(code)h".utf8)
        }
        if let alternateScroll {
            out.append(contentsOf: "\u{1b}[?1007\(alternateScroll ? "h" : "l")".utf8)
        }
        // The eviction boundary can split a mode in two. Rejoin it only
        // after checking the retained suffix, never revive an arbitrary OSC.
        guard !pending.isEmpty else { return out }
        var check = self
        for chunk in chunks {
            for byte in chunk {
                guard !check.pending.isEmpty, byte != Self.esc else { return out }
                if check.accept(byte) {
                    out.append(contentsOf: pending)
                    return out
                }
            }
        }
        return out
    }
}
