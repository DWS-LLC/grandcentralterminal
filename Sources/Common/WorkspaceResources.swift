import Foundation

/// Lightweight, local affinity features from the visible terminal. The caller
/// discards them after inferring scope; neither these tokens nor text are saved.
public enum WorkspaceResources {
    private static let patterns: [(String, NSRegularExpression)] = [
        ("port:", try! NSRegularExpression(pattern: #"(?i)\b(?:localhost|127\.0\.0\.1|0\.0\.0\.0):(\d{2,5})\b"#)),
        ("service:", try! NSRegularExpression(pattern: #"(?i)\bservice\s*[:=]\s*([a-z][a-z0-9_.-]{2,63})"#)),
        ("target:", try! NSRegularExpression(pattern: #"(?i)\btarget\s*[:=]\s*([a-z][a-z0-9_.-]{2,63})"#)),
        ("path:", try! NSRegularExpression(pattern: #"(?<![\w:/])((?:/[\w.-]+){2,})(?![\w./-])"#)),
    ]

    public static func hints(in text: String) -> Set<String> {
        var hints = Set<String>()
        for (kind, pattern) in patterns {
            var count = 0
            pattern.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, stop in
                guard let match, let range = Range(match.range(at: 1), in: text) else { return }
                let token = text[range]
                guard token.utf8.count <= 160 else { return }
                if kind == "port:" && UInt16(token) == nil { return }
                if hints.insert(kind + (kind == "path:" ? String(token) : token.lowercased())).inserted { count += 1 }
                if count == 12 { stop.pointee = true }
            }
        }
        return hints
    }
}
