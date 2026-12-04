// ⌘V and ⌘-click in a pane whose program may run on another machine.
//
//   ⌘V  copied files, an image ─► put on the pane's machine ─► its path is pasted
//   ⌘-click  http://localhost:3000 ─► tunnel to that machine ─► localhost:<port> opens here
//   ⌘-click  src/shot.png:12 ─► resolved from the pane's cwd, there ─► fetched ─► opens here
//
// A pane on this Mac skips the trip: paths paste as they are, files open in place.

import AppKit
import Common

enum PaneFileNote {
    static let timedOut = "the daemon didn't answer"
    static let noDaemon = "this pane's daemon is gone"
}

private let pastedImageName = "paste.png"
private let sayHoldSecs: TimeInterval = 4
private let fetchedMode: Int16 = 0o444
private let cacheFolder = "Grand Central Terminal/remote"
private let quarantineAgent = "Grand Central Terminal"

// What ⌘V has to work with, in the order a terminal wants it.
private enum Pasted {
    case files([URL])
    case text(String)
    case image(Data)  // PNG
    case nothing

    static func read(_ board: NSPasteboard) -> Pasted {
        let files = board.readObjects(forClasses: [NSURL.self],
                                      options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty {
            return .files(files)
        }
        if let text = board.string(forType: .string), !text.isEmpty {
            return .text(text)
        }
        if let png = board.data(forType: .png) {
            return .image(png)
        }
        // Screenshots land as TIFF.
        if let tiff = board.data(forType: .tiff),
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            return .image(png)
        }
        return .nothing
    }
}

// One thing to put on the pane's machine.
private enum Upload {
    case file(URL)
    case bytes(name: String, Data)

    var name: String {
        switch self {
        case .file(let url): return url.lastPathComponent
        case .bytes(let name, _): return name
        }
    }

    // Reads the disk: off-main.
    func load() throws -> Data {
        switch self {
        case .bytes(_, let data):
            return data
        case .file(let url):
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else {
                throw DialError(description: "\(name) is a folder: only files go across")
            }
            guard (values.fileSize ?? 0) <= PaneFileMaxBytes else {
                throw DialError(description: "\(name) is over \(PaneFileMaxBytes >> 20) MiB")
            }
            return try Data(contentsOf: url)
        }
    }
}

extension CanvasView {
    // A line over the pane's bottom-left corner, where a hovered link shows.
    private func say(_ id: PaneID, _ text: String) {
        guard let pane = anyPane(id) else { return }

        pane.linkPreview = text
        DispatchQueue.main.asyncAfter(deadline: .now() + sayHoldSecs) { [weak pane] in
            guard pane?.linkPreview == text else { return }

            pane?.linkPreview = nil
        }
    }

    private func runsHere(_ pane: PaneView) -> Bool {
        pane.meta.host == LocalHost
    }

    // The machine a pane runs on, when this canvas can reach it itself: one
    // of our [host.*]. In an attached session that is only its own machine;
    // the hosts it names are its, not ours.
    private func machine(of pane: PaneView) -> GCTRemoteHost? {
        let owner = hub.owner(of: pane.id)
        guard owner == LocalHost || pane.meta.host == owner else { return nil }

        return GCTConfig.knownRemotes.first { $0.name == pane.meta.host }
    }

    // MARK: Paste

    func pasteClipboard(into host: SurfaceHost) {
        let here = anyPane(host.paneID).map(runsHere) ?? true

        switch Pasted.read(.general) {
        case .text(let text):
            host.paste(text)
        case .files(let urls) where here:
            host.paste(urls.map { ShellWord.quote($0.path) }.joined(separator: " "))
        case .files(let urls):
            upload(urls.map(Upload.file), into: host)
        case .image(let png):
            // Here too: the program wants a path, and the clipboard has none.
            upload([.bytes(name: pastedImageName, png)], into: host)
        case .nothing:
            break
        }
    }

    // One at a time, then every path in one paste.
    private func upload(_ items: [Upload], into host: SurfaceHost, landed: [String] = []) {
        guard let item = items.first else {
            host.paste(landed.map(ShellWord.quote).joined(separator: " "))
            return
        }

        let id = host.paneID
        say(id, "sending \(item.name)…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak host] in
            let loaded = Result { try item.load() }
            DispatchQueue.main.async {
                guard let self, let host else { return }

                switch loaded {
                case .failure(let error):
                    self.say(id, "\(error)")
                case .success(let data):
                    self.hub.paneFile(id, .put, path: item.name, data: data) { [weak self, weak host] reply in
                        guard let self, let host else { return }
                        guard let path = reply.path else {
                            self.say(id, "\(item.name): \(reply.error ?? PaneFileNote.timedOut)")
                            return
                        }

                        self.upload(Array(items.dropFirst()), into: host, landed: landed + [path])
                    }
                }
            }
        }
    }

    // MARK: ⌘-click

    func openLink(_ text: String, from id: PaneID) {
        guard let pane = anyPane(id) else { return }

        switch PaneLink.parse(text) {
        case .url(let url):
            guard !runsHere(pane), let port = PaneLink.loopbackPort(url) else {
                NSWorkspace.shared.open(url)
                return
            }
            openTunneled(url, port: port, pane: pane)
        case .path(let path) where runsHere(pane):
            openHere(path, pane: pane)
        case .path(let path):
            openFetched(path, pane: pane)
        }
    }

    // "src/a.swift:12" in a pane sitting in /repo is /repo/src/a.swift.
    private func openHere(_ path: String, pane: PaneView) {
        let found = PanePath.resolve(path, cwd: pane.meta.cwd, home: NSHomeDirectory(),
                                     exists: FileManager.default.fileExists)
        guard let found else {
            say(pane.id, "no such file: \(path)")
            return
        }

        NSWorkspace.shared.open(URL(fileURLWithPath: found))
    }

    // localhost there is not localhost here: open it through a tunnel.
    private func openTunneled(_ url: URL, port: UInt16, pane: PaneView) {
        let id = pane.id
        let name = pane.meta.host
        guard let host = machine(of: pane) else {
            say(id, "no tunnel: \(name) isn't one of your [host.*]")
            return
        }

        say(id, "tunneling to \(name):\(port)…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let opened = Result { try HostHub.tunnelPort(to: host, remotePort: port) }
            DispatchQueue.main.async {
                guard let self else { return }
                guard case .success(let local) = opened, let through = PaneLink.tunneled(url, localPort: local) else {
                    if case .failure(let error) = opened { self.say(id, "no tunnel: \(error)") }
                    return
                }

                self.say(id, "localhost:\(local) → \(name):\(port)")
                NSWorkspace.shared.open(through)
            }
        }
    }

    // The file is on another machine: fetch a copy, open that.
    private func openFetched(_ path: String, pane: PaneView) {
        let id = pane.id
        let name = pane.meta.host
        say(id, "fetching \(path)…")

        hub.paneFile(id, .get, path: path) { [weak self] reply in
            guard let self else { return }
            guard let remote = reply.path, let data = reply.data else {
                self.say(id, reply.error ?? PaneFileNote.timedOut)
                return
            }

            do {
                let copy = try Self.keepFetched(data, from: name, at: remote)
                self.say(id, "a copy of \(name):\(remote)")
                NSWorkspace.shared.open(copy)
            } catch {
                self.say(id, "\(error.localizedDescription)")
            }
        }
    }

    // ~/Library/Caches/Grand Central Terminal/remote/<host>/<its path>
    //
    // Read-only, never executable, and quarantined like any download: a
    // ⌘-click must not be a way for another machine to run something here.
    private static func keepFetched(_ data: Data, from host: String, at remote: String) throws -> URL {
        let fm = FileManager.default
        var url = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent(cacheFolder)
            .appendingPathComponent(PeerConfig.sanitizedName(host))
        // The path is the other machine's word: no ".." gets to climb out.
        for part in remote.split(separator: "/") where part != "." && part != ".." {
            url.appendPathComponent(String(part))
        }

        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: url)
        guard fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: fetchedMode]) else {
            throw DialError(description: "can't write \(url.path)")
        }

        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload,
            kLSQuarantineAgentNameKey as String: quarantineAgent,
        ]
        try url.setResourceValues(values)
        return url
    }
}
