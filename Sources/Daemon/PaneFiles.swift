// Files to and from this machine, for a pane that runs here.
//
//   put: a pasted image ─► <tmp>/gct-paste-<uid>/3fa9c1d2-paste.png (0600)
//        the client then types that path into the pane
//   get: "src/a.png" as the pane printed it ─► /repo/src/a.png ─► its bytes,
//        a chunk at a time when the client asks from an offset

import Foundation
import Common

struct PaneFileError: Error, CustomStringConvertible {
    let description: String
}

enum PaneFiles {
    private static let dirPrefix = "gct-paste-"
    private static let privateDirMode: Int16 = 0o700
    private static let privateFile: Int16 = 0o600
    private static let othersMask: Int16 = 0o077
    private static let keepSecs: TimeInterval = 24 * 3600
    private static let tagBytes = 4
    private static let fallbackName = "file"
    private static let nameChars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")

    static func serve(_ req: PaneFile, cwd: String) -> FileReply {
        do {
            switch req.op {
            case .put:
                return FileReply(reqID: req.reqID, path: try put(name: req.path, data: req.data ?? Data()))
            case .get:
                if let offset = req.offset {
                    return try chunk(req, from: offset, cwd: cwd)
                }
                let found = try get(req.path, cwd: cwd)
                return FileReply(reqID: req.reqID, path: found.path, data: found.data)
            }
        } catch {
            return FileReply(reqID: req.reqID, error: "\(error)")
        }
    }

    private static func put(name: String, data: Data) throws -> String {
        guard data.count <= PaneFileMaxBytes else { throw PaneFileError(description: tooBig(data.count)) }

        let dir = try pasteDir()
        sweep(dir)

        // A random tag: two pastes named paste.png must not collide.
        var rng = SystemRandomNumberGenerator()
        let tag = (0..<tagBytes).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &rng)) }.joined()
        let path = "\(dir)/\(tag)-\(safeName(name))"
        guard FileManager.default.createFile(atPath: path, contents: data,
                                             attributes: [.posixPermissions: privateFile]) else {
            throw PaneFileError(description: "can't write \(path)")
        }
        return path
    }

    private static func chunk(_ req: PaneFile, from offset: UInt64, cwd: String) throws -> FileReply {
        let (path, attrs) = try find(req.path, cwd: cwd)
        guard let file = FileHandle(forReadingAtPath: path) else {
            throw PaneFileError(description: "can't read \(path)")
        }
        defer { try? file.close() }

        try file.seek(toOffset: offset)
        let data = try file.read(upToCount: PaneFileChunkBytes) ?? Data()
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let changed = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return FileReply(reqID: req.reqID, path: path, data: data, size: size, stamp: "\(size) \(changed)")
    }

    private static func get(_ raw: String, cwd: String) throws -> (path: String, data: Data) {
        let (path, attrs) = try find(raw, cwd: cwd)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard size <= PaneFileMaxBytes else { throw PaneFileError(description: tooBig(size)) }
        guard let data = FileManager.default.contents(atPath: path) else {
            throw PaneFileError(description: "can't read \(path)")
        }
        return (path, data)
    }

    // The regular file a pane's text names. Never a fifo or a device: reading
    // one would block, or never end.
    private static func find(_ raw: String, cwd: String) throws -> (path: String, attrs: [FileAttributeKey: Any]) {
        let fm = FileManager.default
        guard let path = PanePath.resolve(raw, cwd: cwd, home: daemonHome(), exists: fm.fileExists) else {
            throw PaneFileError(description: "no such file: \(raw)")
        }

        let attrs = try fm.attributesOfItem(atPath: (path as NSString).resolvingSymlinksInPath)
        guard attrs[.type] as? FileAttributeType == .typeRegular else {
            throw PaneFileError(description: "not a file: \(path)")
        }
        return (path, attrs)
    }

    // Ours alone, even in a shared /tmp: someone else's directory of the same
    // name would hand them every paste.
    private static func pasteDir() throws -> String {
        try privateDir((NSTemporaryDirectory() as NSString).appendingPathComponent("\(dirPrefix)\(getuid())"))
    }

    static func privateDir(_ dir: String) throws -> String {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: false,
                                attributes: [.posixPermissions: privateDirMode])

        let attrs = try fm.attributesOfItem(atPath: dir)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.int16Value ?? othersMask
        let owner = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value
        guard attrs[.type] as? FileAttributeType == .typeDirectory, owner == getuid(),
              mode & othersMask == 0 else {
            throw PaneFileError(description: "\(dir) isn't a private directory of ours")
        }
        return dir
    }

    // Yesterday's pastes have been read by now.
    private static func sweep(_ dir: String) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-keepSecs)
        for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
            let path = "\(dir)/\(name)"
            guard let made = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  made < cutoff else { continue }

            try? fm.removeItem(atPath: path)
        }
    }

    // The last path component, with anything odd as "-": never a way out of the dir.
    static func safeName(_ raw: String) -> String {
        let last = (raw as NSString).lastPathComponent
        let cleaned = String(last.unicodeScalars.map { nameChars.contains($0) ? Character($0) : "-" })
        let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        return trimmed.isEmpty ? fallbackName : cleaned
    }

    private static func tooBig(_ bytes: Int) -> String {
        "too big: \(bytes >> 20) MiB, the limit is \(PaneFileMaxBytes >> 20)"
    }
}
