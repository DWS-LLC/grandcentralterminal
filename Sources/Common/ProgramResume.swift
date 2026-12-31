// Program Resume Protocol (OSC 7577): the wire side. The daemon scans a
// pane's output for reports, verifies them against the pane's token, and
// keeps the accepted command as the pane's resume record. Spec:
// https://www.superlogical.com/rex/docs/build/program-resume

import Foundation

public enum ProgramResume {
    // The spec's minimum total length is 2048 bytes; a longer body is not
    // parsed (it cannot be verified in full), so it is dropped unseen.
    public static let maxBody = 2048
    // `time` must be within this many seconds of the terminal's clock.
    public static let timeWindow: Int64 = 60
    public static let maxArgv = 64

    // A verified, accepted report. `argv == nil` is a clear.
    public struct Report: Equatable, Sendable {
        public var pid: Int32
        public var time: Int64
        public var argv: [String]?
        public var cwd: String?
    }

    public enum Verdict: Equatable, Sendable {
        // No effect at all: bad mac, bad or stale time, no usable time.
        case ignore
        // Verified but refused: the owner's records are removed.
        case reject(pid: Int32?)
        case accept(Report)
    }

    // Finds OSC 7577 bodies in a pane's raw output. A body is the text
    // between `ESC ] 7577 ;` and its terminator (BEL or ESC \). Stateful:
    // a report may be split across reads, so one scanner per pane, fed by
    // that pane's reader thread only.
    public struct Scanner: Sendable {
        private enum State: Equatable {
            case ground, esc, prefix(Int), body, bodyEsc
        }
        private let prefix: [UInt8]
        private static let esc: UInt8 = 0x1b
        private var state = State.ground
        private var buf = [UInt8]()
        private var overflow = false

        // `code`: the OSC number to look for; the working directory is 7.
        public init(code: Int = 7577) {
            prefix = Array("\(code);".utf8)
        }

        public mutating func feed(_ data: Data) -> [[UInt8]] {
            var out = [[UInt8]]()
            for byte in data {
                switch state {
                case .ground:
                    if byte == Self.esc { state = .esc }
                case .esc:
                    if byte == 0x5d {  // ]
                        state = .prefix(0)
                    } else {
                        state = byte == Self.esc ? .esc : .ground
                    }
                case .prefix(let i):
                    if byte == prefix[i] {
                        if i + 1 == prefix.count {
                            state = .body
                            buf.removeAll(keepingCapacity: true)
                            overflow = false
                        } else {
                            state = .prefix(i + 1)
                        }
                    } else {
                        state = byte == Self.esc ? .esc : .ground
                    }
                case .body:
                    if byte == 0x07 {
                        if !overflow { out.append(buf) }
                        state = .ground
                    } else if byte == Self.esc {
                        state = .bodyEsc
                    } else if overflow {
                        continue
                    } else if buf.count < ProgramResume.maxBody {
                        buf.append(byte)
                    } else {
                        overflow = true
                    }
                case .bodyEsc:
                    if byte == 0x5c {  // ESC \
                        if !overflow { out.append(buf) }
                        state = .ground
                    } else {
                        // Not a terminator: the sequence is broken, drop it.
                        state = byte == Self.esc ? .esc : .ground
                    }
                }
            }
            return out
        }
    }

    // Checks one body (the text between `OSC 7577 ;` and its terminator).
    // `token` is the owning pane's token; `now` is the terminal's clock in
    // seconds; `lastTime` is the time of the last report accepted for a pid.
    public static func verify(_ body: [UInt8], token: String, now: Int64,
                              lastTime: (Int32) -> Int64?) -> Verdict {
        // The mac is the last key: `:mac=` plus 64 hex characters at the end.
        let macKey: [UInt8] = Array(":mac=".utf8)
        let macLen = macKey.count + 64
        guard body.count >= macLen + 1 else { return .ignore }
        let macAt = body.count - macLen
        guard Array(body[macAt..<(macAt + macKey.count)]) == macKey else { return .ignore }
        let macHex = body[(macAt + macKey.count)...]
        guard macHex.allSatisfy(isLowerHex) else { return .ignore }

        // mac = SHA-256(bytes before ":mac=" + ":" + token).
        var signed = Array(body[0..<macAt])
        signed.append(0x3a)
        signed.append(contentsOf: Array(token.utf8))
        guard SHA256.hex(signed) == String(decoding: macHex, as: UTF8.self) else { return .ignore }

        // Verified from here on: a refusal can remove the owner's records.
        let message = String(decoding: body[0..<macAt], as: UTF8.self)
        guard body[0..<macAt].allSatisfy({ $0 < 0x80 }) else { return .reject(pid: nil) }
        var pairs = [String: String]()
        var malformed = false
        for part in message.split(separator: ":", omittingEmptySubsequences: false) {
            guard let eq = part.firstIndex(of: "=") else { malformed = true; break }
            let key = String(part[..<eq])
            let value = String(part[part.index(after: eq)...])
            guard !key.isEmpty, key.allSatisfy({ $0 >= "a" && $0 <= "z" }),
                  value.allSatisfy(isValueChar), pairs[key] == nil else {
                malformed = true
                break
            }
            pairs[key] = value
        }

        // pid and time gate everything: without a usable time the report
        // cannot be checked, so it is ignored; without a pid it has no owner.
        guard let timeText = pairs["time"], let time = positiveInt64(timeText),
              abs(now - time) <= timeWindow else { return .ignore }
        guard let pidText = pairs["pid"], let pid = positiveInt32(pidText) else {
            return .ignore
        }
        if let last = lastTime(pid), time < last { return .ignore }

        if malformed { return .reject(pid: pid) }
        if pairs["need"] != nil { return .reject(pid: pid) }  // no extension keys

        let argvText = pairs["argv"]
        let clearText = pairs["clear"]
        guard (argvText == nil) != (clearText == nil) else { return .reject(pid: pid) }
        if let clearText {
            guard clearText == "1" else { return .reject(pid: pid) }
            return .accept(Report(pid: pid, time: time, argv: nil, cwd: nil))
        }

        var cwd: String?
        if let cwdText = pairs["cwd"] {
            guard let bytes = decodeBase64(cwdText), let text = utf8Text(bytes),
                  text.hasPrefix("/"), !hasControl(text) else { return .reject(pid: pid) }
            cwd = text
        }

        let elements = argvText!.split(separator: ",", omittingEmptySubsequences: false)
        guard elements.count <= maxArgv else { return .reject(pid: pid) }
        var argv = [String]()
        for (i, element) in elements.enumerated() {
            guard let bytes = decodeBase64(String(element)), let text = utf8Text(bytes),
                  !hasControl(text) else { return .reject(pid: pid) }
            // The first element is the program: empty, `-`-prefixed, or a
            // relative path is refused; a bare name is looked up on PATH.
            if i == 0 {
                guard !text.isEmpty, !text.hasPrefix("-"),
                      !text.contains("/") || text.hasPrefix("/") else {
                    return .reject(pid: pid)
                }
            }
            argv.append(text)
        }
        return .accept(Report(pid: pid, time: time, argv: argv, cwd: cwd))
    }

    private static func isLowerHex(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
    }

    // value := [A-Za-z0-9_.,+/=-]*
    private static func isValueChar(_ c: Character) -> Bool {
        guard let a = c.asciiValue else { return false }
        return (a >= 0x30 && a <= 0x39) || (a >= 0x41 && a <= 0x5a) || (a >= 0x61 && a <= 0x7a)
            || c == "_" || c == "." || c == "," || c == "+" || c == "/" || c == "=" || c == "-"
    }

    private static func positiveInt64(_ text: String) -> Int64? {
        guard let first = text.first, first != "0", text.allSatisfy(\.isASCII),
              text.allSatisfy(\.isNumber) else { return nil }
        return Int64(text)
    }

    private static func positiveInt32(_ text: String) -> Int32? {
        guard let v = positiveInt64(text), v <= Int64(Int32.max) else { return nil }
        return Int32(v)
    }

    // Strict standard base64: padding optional, but if present it must be
    // exact. Empty input is an empty element.
    static func decodeBase64(_ text: String) -> [UInt8]? {
        let padCount = text.reversed().prefix { $0 == "=" }.count
        guard padCount <= 2 else { return nil }
        let body = text.dropLast(padCount)
        guard body.allSatisfy({ c in
            c.isASCII && (c.isLetter || c.isNumber || c == "+" || c == "/")
        }) else { return nil }
        if padCount > 0 {
            guard text.count % 4 == 0 else { return nil }
        } else {
            guard body.count % 4 != 1 else { return nil }
        }
        var padded = String(body)
        while padded.count % 4 != 0 { padded += "=" }
        guard let data = Data(base64Encoded: padded) else { return nil }
        return [UInt8](data)
    }

    private static func utf8Text(_ bytes: [UInt8]) -> String? {
        String(data: Data(bytes), encoding: .utf8)
    }

    // U+0000-U+001F, U+007F, U+0080-U+009F.
    private static func hasControl(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            s.value < 0x20 || (s.value >= 0x7f && s.value <= 0x9f)
        }
    }
}
