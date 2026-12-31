// A copy of a file on the machine a pane runs on, pulled a chunk at a time so
// a video doesn't have to fit in one frame and typing gets in between.
//
//   get @0 ─► 1 MiB ─► get @1M ─► … ─► size reached ─► into the cache, sealed
//
// The copy lands at
//   ~/Library/Caches/Grand Central Terminal/remote/<machine>/<its path>
// read-only, never executable, and quarantined like any download: a link must
// not be a way for another machine to run something here.

import AppKit
import Common

private let sealedMode: Int16 = 0o444
private let cacheFolder = "Grand Central Terminal/remote"
private let quarantineAgent = "Grand Central Terminal"

final class RemoteFetch {
    struct Copy {
        let file: URL
        let remotePath: String
    }

    typealias Ask = (_ path: String, _ offset: UInt64, _ done: @escaping (FileReply) -> Void) -> Void

    private static let maxBytes: UInt64 = 4 << 30
    // Below this it's over before anyone could read a percentage.
    private static let progressFloor: UInt64 = 8 << 20

    private let machine: [String]  // cache folders: host, then its typed ssh
    private let ask: Ask
    private let progress: (Int) -> Void
    private let done: (Result<Copy, DialError>) -> Void

    private let disk = DispatchQueue(label: "gct.fetch", qos: .userInitiated)
    private let part = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var file: FileHandle?
    private var got: UInt64 = 0
    private var stamp: String?
    private var percent = -1
    private var ended = false

    init(machine: [String], ask: @escaping Ask, progress: @escaping (Int) -> Void,
         done: @escaping (Result<Copy, DialError>) -> Void) {
        self.machine = machine
        self.ask = ask
        self.progress = progress
        self.done = done
    }

    deinit {
        try? file?.close()
        try? FileManager.default.removeItem(at: part)
    }

    func start(_ path: String) {
        guard FileManager.default.createFile(atPath: part.path, contents: nil),
              let opened = try? FileHandle(forWritingTo: part) else {
            finish(.failure(DialError(description: "can't write \(part.path)")))
            return
        }

        file = opened
        next(path)
    }

    /// A newer click took over: no more chunks, no callback.
    func cancel() {
        ended = true
    }

    private func next(_ path: String) {
        ask(path, got) { [weak self] reply in self?.take(reply) }
    }

    private func take(_ reply: FileReply) {
        guard !ended else { return }
        guard let path = reply.path, let data = reply.data else {
            finish(.failure(DialError(description: reply.error ?? PaneFileNote.timedOut)))
            return
        }
        // An older daemon ignores the offset and sends the lot, with no size.
        let size = reply.size ?? UInt64(data.count)
        guard size <= Self.maxBytes else {
            finish(.failure(DialError(description: "too big: \(size >> 30) GiB")))
            return
        }
        guard got == 0 || reply.stamp == stamp else {
            finish(.failure(DialError(description: "it changed while it was being fetched")))
            return
        }

        stamp = reply.stamp
        got += UInt64(data.count)
        let whole = got >= size
        guard whole || !data.isEmpty else {
            finish(.failure(DialError(description: "it ended early")))
            return
        }

        tell(size)
        disk.async { [weak self] in
            guard let self else { return }
            let kept = Result { () -> Copy? in
                try self.file?.write(contentsOf: data)
                return whole ? try self.seal(path) : nil
            }
            DispatchQueue.main.async { self.wrote(kept, path) }
        }
    }

    private func wrote(_ kept: Result<Copy?, Error>, _ path: String) {
        guard !ended else { return }

        switch kept {
        case .failure(let error):
            finish(.failure(DialError(description: error.localizedDescription)))
        case .success(let copy?):
            finish(.success(copy))
        case .success(nil):
            // By its full path from here on: the pane may cd meanwhile.
            next(path)
        }
    }

    private func tell(_ size: UInt64) {
        guard size > Self.progressFloor else { return }

        let now = Int(got * 100 / size)
        guard now != percent else { return }

        percent = now
        progress(now)
    }

    private func finish(_ result: Result<Copy, DialError>) {
        ended = true
        done(result)
    }

    private func seal(_ remote: String) throws -> Copy {
        try file?.close()
        file = nil

        let fm = FileManager.default
        var url = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent(cacheFolder)
        // All of it is the other machine's word: no ".." gets to climb out.
        let parts = machine.map(PeerConfig.sanitizedName) + remote.split(separator: "/").map(String.init)
        for name in parts where !name.isEmpty && name != "." && name != ".." {
            url.appendPathComponent(name)
        }

        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: url)
        try fm.moveItem(at: part, to: url)
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload,
            kLSQuarantineAgentNameKey as String: quarantineAgent,
        ]
        // Quarantine before the seal: a read-only file takes no attributes.
        try url.setResourceValues(values)
        try fm.setAttributes([.posixPermissions: sealedMode], ofItemAtPath: url.path)
        return Copy(file: url, remotePath: remote)
    }
}
