// ⌘V and ⌘-click in a pane whose program may run on another machine.
//
//   ⌘V  copied files, an image ─► put on the pane's machine ─► its path is pasted
//   ⌘-click  http://localhost:3000 ─► tunnel to that machine ─► localhost:3000 opens here
//   ⌘-click  src/shot.png:12 ─► resolved from the pane's cwd, there ─► fetched ─► opens here
//   ⇧⌘-click, ⌘Y  the same file ─► Quick Look
//   a program's xdg-open, $BROWSER ─► the same, after asking if you aren't looking
//
// "That machine" is wherever the program is: a [host.*], the far end of an ssh
// someone typed, or both. The pane's daemon works that out (PaneReach).
// A pane on this Mac skips the trip: paths paste as they are, files open in place.

import AppKit
import Common

enum PaneFileNote {
    static let timedOut = "the daemon didn't answer"
    static let noDaemon = "this pane's daemon is gone"
}

private let pastedImageName = "paste.png"
private let sayHoldSecs: TimeInterval = 4
// A program gets this many seconds between links it opens unasked.
private let programLinkGap: TimeInterval = 2
private let shownLinkMax = 300
private let escapeKey = "\u{1b}"

enum LinkIntent {
    case open     // the app the Mac opens such things with
    case preview  // Quick Look; a web page has none, so it opens
}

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
        pane.meta.host == LocalHost && pane.meta.ssh == nil
    }

    // Where the pane's program is, outermost first: ["enterprise", "me@db"].
    private func whereabouts(_ meta: PaneMeta) -> [String] {
        (meta.host == LocalHost ? [] : [meta.host]) + (meta.ssh.map { [$0] } ?? [])
    }

    // The same for people: "enterprise → me@db", without ssh's flags.
    private func label(_ meta: PaneMeta) -> String {
        whereabouts(meta).map { $0.split(separator: " ").last.map(String.init) ?? $0 }.joined(separator: " → ")
    }

    // For a daemon too old to be asked (ReachProtoVersion): the machine a pane
    // runs on, when this canvas can reach it itself.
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

    func openLink(_ text: String, from id: PaneID, as intent: LinkIntent) {
        guard let pane = anyPane(id) else { return }

        switch PaneLink.parse(text) {
        case .url(let url):
            openURL(url, pane: pane)
        case .path(let path) where runsHere(pane):
            openHere(path, pane: pane, as: intent)
        case .path(let path):
            openFetched(path, pane: pane, as: intent)
        }
    }

    /// ⌘Y: Quick Look what the pointer is on, or put the preview away.
    func previewHovered() {
        if preview.close() { return }
        guard let id = linkPane, let link = anyPane(id)?.hoveredLink else { return }

        openLink(link, from: id, as: .preview)
    }

    private func show(_ file: URL, as intent: LinkIntent) {
        switch intent {
        case .open: NSWorkspace.shared.open(file)
        case .preview: preview.show(file)
        }
    }

    // "src/a.swift:12" in a pane sitting in /repo is /repo/src/a.swift.
    private func openHere(_ path: String, pane: PaneView, as intent: LinkIntent) {
        let found = PanePath.resolve(path, cwd: pane.meta.cwd, home: NSHomeDirectory(),
                                     exists: FileManager.default.fileExists)
        guard let found else {
            say(pane.id, "no such file: \(path)")
            return
        }

        show(URL(fileURLWithPath: found), as: intent)
    }

    // localhost there is not localhost here: tunnel first. A sign-in page
    // needs one too, for the localhost it sends the browser back to.
    private func openURL(_ url: URL, pane: PaneView) {
        let callback = PaneLink.callbackPort(url)
        guard !runsHere(pane), let port = PaneLink.loopbackPort(url) ?? callback else {
            NSWorkspace.shared.open(url)
            return
        }

        let id = pane.id
        let there = "\(label(pane.meta)):\(port)"
        say(id, "tunneling to \(there)…")
        reach(port, from: pane) { [weak self] result in
            guard let self else { return }

            switch result {
            case .failure(let why):
                self.say(id, "no tunnel: \(why)")
                // The page is still worth having; only its way back is broken.
                if callback != nil { NSWorkspace.shared.open(url) }
            case .success(let local) where callback != nil:
                self.say(id, local == port ? "localhost:\(local) → \(there)"
                                           : "port \(port) is taken here: the sign-in can't get back to \(there)")
                NSWorkspace.shared.open(url)
            case .success(let local):
                self.say(id, "localhost:\(local) → \(there)")
                if let through = PaneLink.tunneled(url, localPort: local) { NSWorkspace.shared.open(through) }
            }
        }
    }

    private func reach(_ port: UInt16, from pane: PaneView, done: @escaping (Result<UInt16, DialError>) -> Void) {
        hub.reach(pane.id, port: port, directly: machine(of: pane), done: done)
    }

    // The file is on another machine: fetch a copy, open that. A second click
    // in the same pane replaces the first.
    private func openFetched(_ path: String, pane: PaneView, as intent: LinkIntent) {
        let id = pane.id
        let machine = label(pane.meta)
        say(id, "fetching \(path)…")

        fetches[id]?.cancel()
        let fetch = RemoteFetch(machine: whereabouts(pane.meta), ask: { [weak self] path, offset, done in
            self?.hub.paneFile(id, .get, path: path, offset: offset, done: done)
        }, progress: { [weak self] percent in
            self?.say(id, "fetching \(path)… \(percent)%")
        }, done: { [weak self] result in
            guard let self else { return }
            self.fetches[id] = nil

            switch result {
            case .failure(let why):
                self.say(id, "\(path): \(why)")
            case .success(let copy):
                self.say(id, "a copy of \(machine):\(copy.remotePath)")
                self.show(copy.file, as: intent)
            }
        })
        fetches[id] = fetch
        fetch.start(path)
    }

    // MARK: Links a program opens

    // `gh auth login` on a box with no screen. Straight through when you're
    // looking at that pane, since you just ran it; anything else asks, so a
    // remote machine can't throw tabs at you. Files are only ever previewed.
    func programOpened(_ link: String, in id: PaneID, owner: String) {
        guard let pane = anyPane(id) else { return }
        if case .url(let url) = PaneLink.parse(link), !PaneLink.isWeb(url) { return }

        let now = Date()
        if isWatching(id), now.timeIntervalSince(lastProgramLink) > programLinkGap {
            lastProgramLink = now
            openLink(link, from: id, as: .preview)
            return
        }

        // One question at a time: the rest of a burst is dropped.
        guard let window, window.attachedSheet == nil else { return }

        let from = [label(pane.meta), pane.displayName].filter { !$0.isEmpty }.joined(separator: " · ")
        postNotice(id, title: nil, body: "Wants to open \(link.prefix(shownLinkMax))")
        let alert = NSAlert()
        alert.messageText = "Open a link from \(from)?"
        alert.informativeText = String(link.prefix(shownLinkMax))
        let open = alert.addButton(withTitle: "Open")
        let refuse = alert.addButton(withTitle: "Don't Open")
        // It lands while you're typing: Return or Space must not say yes.
        open.keyEquivalent = ""
        refuse.keyEquivalent = escapeKey
        alert.window.initialFirstResponder = refuse
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }

            self.lastProgramLink = Date()
            // The session may have been switched away from meanwhile.
            self.withCanvas(owner) { self.openLink(link, from: id, as: .preview) }
        }
    }

    private func isWatching(_ id: PaneID) -> Bool {
        let focused = hud.focusedID == id || (cur === viewedCanvas && focusedID == id)
        return NSApp.isActive && window?.isKeyWindow == true && focused
    }

    // MARK: Ports that forward themselves (`forward = "auto"`)

    // A pane's ports, as its daemon last saw them. `old` nil: just attached.
    func followPorts(from old: PaneMeta?, to new: PaneMeta) {
        let had = Set(old?.ports ?? [])
        let has = Set(new.ports ?? [])
        if let old, old.ssh != new.ssh {
            hub.releaseTunnels(new.id)
        } else if !had.isSubset(of: has) {
            hub.releaseTunnels(new.id, ports: had.subtracting(has))
        }

        // In an attached session every pane is its machine's.
        let owner = hub.owner(of: new.id)
        let host = owner == LocalHost ? new.host : owner
        guard new.ssh == nil, GCTConfig.knownRemotes.first(where: { $0.name == host })?.forward == .auto else { return }

        let id = new.id
        for port in has.subtracting(had) {
            hub.reach(id, port: port, directly: nil) { [weak self] result in
                switch result {
                case .success(let local):
                    self?.say(id, "localhost:\(local) → \(new.host):\(port)")
                case .failure(let why):
                    NSLog("[gct] forwarding \(new.host):\(port): \(why)")
                }
            }
        }
    }
}
