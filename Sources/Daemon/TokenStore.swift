// The network token: what a machine must know to link to this daemon.
//
//   --token / GCT_TOKEN at launch   wins, every launch
//   <state dir>/token (0600)        written by `gctd token set|rotate`
//   neither                         open: the ticket alone gets you in
//
// The token never crosses the network in the clear: gctnet sends it inside
// post-quantum QUIC, and only after the daemon proved its identity.

import Foundation
import Common

struct TokenStoreError: Error, CustomStringConvertible {
    let description: String
}

struct TokenStore {
    let path: String

    private static let randomBytes = 32
    private static let privateMode: Int16 = 0o600

    func load() -> String? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    // Temp + rename, born 0600: the secret is never briefly world-readable.
    func save(_ token: String) throws {
        let tmp = path + ".tmp"
        let fm = FileManager.default
        guard fm.createFile(atPath: tmp, contents: Data((token + "\n").utf8),
                            attributes: [.posixPermissions: Self.privateMode]) else {
            throw TokenStoreError(description: "can't write \(tmp)")
        }
        guard rename(tmp, path) == 0 else {
            throw TokenStoreError(description: "can't replace \(path) (errno \(errno))")
        }
    }

    /// 256 random bits, base64url: long enough that guessing is hopeless.
    static func random() -> String {
        var rng = SystemRandomNumberGenerator()
        let bytes = (0..<randomBytes).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
