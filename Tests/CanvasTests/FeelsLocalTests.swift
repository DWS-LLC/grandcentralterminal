import AppKit
import CGhostty
import Common
import Metal
import XCTest
@testable import GrandCentralTerminal

final class FeelsLocalTests: XCTestCase {
    private func wait(_ secs: TimeInterval = 5, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(secs)
        while !done(), Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(done())
    }

    // MARK: RemoteFetch

    private func fetch(_ path: String, machine: [String], _ replies: [FileReply]) -> (Result<RemoteFetch.Copy, DialError>?, [UInt64]) {
        var queue = replies
        var offsets = [UInt64]()
        var result: Result<RemoteFetch.Copy, DialError>?
        let f = RemoteFetch(machine: machine, ask: { _, offset, done in
            offsets.append(offset)
            done(queue.removeFirst())
        }, progress: { _ in }, done: { result = $0 })
        f.start(path)
        wait { result != nil }
        return (result, offsets)
    }

    private func chunk(_ s: String, of size: UInt64?, stamp: String? = "v1", at path: String) -> FileReply {
        FileReply(reqID: "", path: path, data: Data(s.utf8), size: size, stamp: stamp)
    }

    func testChunksBecomeOneSealedFile() throws {
        let host = "test-\(UUID().uuidString)"
        let (result, offsets) = fetch("a.txt", machine: [host, "me@db"], [
            chunk("abc", of: 5, at: "/../../w/a.txt"), chunk("de", of: 5, at: "/../../w/a.txt"),
        ])
        let copy = try XCTUnwrap(result).get()
        let root = copy.file.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertEqual(offsets, [0, 3])
        XCTAssertEqual(try String(contentsOf: copy.file, encoding: .utf8), "abcde")
        // ".." from the far side didn't climb out of the host's folder.
        XCTAssertEqual(root.lastPathComponent, host)
        XCTAssertTrue(copy.file.path.hasSuffix("/\(host)/me-db/w/a.txt"), copy.file.path)
        let mode = try FileManager.default.attributesOfItem(atPath: copy.file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o444)
        XCTAssertNotNil(try copy.file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties)
    }

    func testAFileThatChangedIsNotGlued() {
        let (result, _) = fetch("a", machine: ["h"], [
            chunk("abc", of: 5, at: "/a"), chunk("de", of: 5, stamp: "v2", at: "/a"),
        ])
        XCTAssertThrowsError(try result?.get())
    }

    func testATruncatedFileFailsInsteadOfLooping() {
        let (result, _) = fetch("a", machine: ["h"], [chunk("abc", of: 5, at: "/a"), chunk("", of: 5, at: "/a")])
        XCTAssertThrowsError(try result?.get())
    }

    // MARK: ⇧⌘-click

    private final class Clicks: GhosttyAppDelegate {
        var opened = [(String, LinkIntent)]()
        func surfaceOpen(_ host: SurfaceHost, _ url: String) { opened.append((url, host.clickIntent)) }
        func surfaceResize(_ host: SurfaceHost, _ grid: TerminalGrid, initial: Bool) {}
        func surfaceClose(_ host: SurfaceHost, confirmed: Bool) {}
        func surfaceTitle(_ host: SurfaceHost, _ title: String) {}
        func surfacePwd(_ host: SurfaceHost, _ pwd: String) {}
        func surfaceBell(_ host: SurfaceHost) {}
        func surfaceNotify(_ host: SurfaceHost, title: String?, body: String) {}
        func surfaceProgress(_ host: SurfaceHost, state: String, progress: Int?) {}
        func surfaceClipboard(_ host: SurfaceHost, text: String) {}
        func surfacePointer(_ host: SurfaceHost, _ shape: PointerShape) {}
        func surfaceLink(_ host: SurfaceHost, _ url: String?) {}
    }

    @MainActor
    func testShiftCommandClickPreviewsUnlessTheProgramHasTheMouse() throws {
        guard MTLCreateSystemDefaultDevice() != nil, !NSScreen.screens.isEmpty else {
            throw XCTSkip("Needs a display and Metal")
        }
        _ = NSApplication.shared
        let win = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 1200, height: 900),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        let canvas = CanvasView(frame: NSRect(origin: .zero, size: win.frame.size))
        win.contentView = canvas
        canvas.setupTerminals(GhosttyApp(delegate: canvas, loadUserConfig: false))
        canvas.refreshCellMetrics(owner: LocalHost)
        let size = try XCTUnwrap(canvas.cur.cells).frame(cols: 80, rows: 24)
        let meta = PaneMeta(id: PaneID(), rect: Rect(x: 0, y: 0, w: size.w, h: size.h),
                            name: nil, cwd: "/", host: LocalHost, title: nil, exited: false)
        canvas.makePaneView(meta)
        let host = try XCTUnwrap(canvas.panes[meta.id]?.host)
        defer { host.close() }
        wait { host.reportedGrid != nil }
        let clicks = Clicks()
        host.delegate = clicks

        // A page of links, so any cell near the middle is on one.
        host.feed(Data((String(repeating: "http://localhost:3000/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\n", count: 20)).utf8))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))

        func click(_ mods: ghostty_input_mods_e) {
            host.mousePos(x: -1, y: -1, mods: mods)
            host.mousePos(x: 120, y: 120, mods: mods)
            host.mouseButton(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, mods)
            host.mouseButton(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, mods)
        }
        let cmd = GHOSTTY_MODS_SUPER
        let shiftCmd = ghostty_input_mods_e(GHOSTTY_MODS_SUPER.rawValue | GHOSTTY_MODS_SHIFT.rawValue)

        click(cmd)
        click(shiftCmd)
        XCTAssertEqual(clicks.opened.map(\.1), [.open, .preview])
        XCTAssertTrue(clicks.opened.allSatisfy { $0.0.hasPrefix("http://localhost:3000/") })
        XCTAssertEqual(host.clickIntent, .open)

        // Mouse reporting on: ⇧⌘ is how you reach a link at all, so it opens.
        host.feed(Data("\u{1b}[?1000h\u{1b}[?1006h".utf8))
        let surface = try XCTUnwrap(host.surfaceIfOpen())
        wait { ghostty_surface_mouse_captured(surface) }
        click(shiftCmd)
        XCTAssertEqual(clicks.opened.map(\.1), [.open, .preview, .open])
    }

    // MARK: Consent

    // Nobody is looking at this pane: ask, and don't let a stray Return agree.
    @MainActor
    func testAProgramsLinkAsksAndReturnIsNotYes() throws {
        _ = NSApplication.shared
        let win = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 600, height: 400),
                           styleMask: [.titled], backing: .buffered, defer: false)
        let canvas = CanvasView(frame: NSRect(origin: .zero, size: win.frame.size))
        win.contentView = canvas
        let meta = PaneMeta(id: PaneID(), rect: Rect(x: 0, y: 0, w: 400, h: 300), name: "build",
                            cwd: "/", host: "far", title: nil, exited: false)
        canvas.panes[meta.id] = PaneView(meta: meta)

        canvas.programOpened("slack://open", in: meta.id, owner: LocalHost)
        XCTAssertNil(win.attachedSheet, "http(s) and paths only")

        canvas.programOpened("https://example.com/", in: meta.id, owner: LocalHost)
        wait { win.attachedSheet != nil }
        let sheet = try XCTUnwrap(win.attachedSheet)
        defer { win.endSheet(sheet, returnCode: .cancel) }
        let buttons = Self.buttons(in: try XCTUnwrap(sheet.contentView))
        XCTAssertEqual(buttons.first { $0.title == "Open" }?.keyEquivalent, "")
        XCTAssertFalse(buttons.contains { $0.keyEquivalent == "\r" })
    }

    private static func buttons(in view: NSView) -> [NSButton] {
        view.subviews.flatMap { ($0 as? NSButton).map { [$0] } ?? buttons(in: $0) }
    }

    // MARK: Attached session: its daemon's answer, then our own tunnel to it

    private final class Quiet: CanvasConnDelegate {
        func connWelcome(_ panes: [PaneMeta], _ groups: [GroupMeta], owner: String) {}
        func connPaneCreated(_ meta: PaneMeta, owner: String) {}
        func connPaneMeta(_ meta: PaneMeta, owner: String) {}
        func connOutput(_ id: PaneID, _ data: Data, source: OutputSource, owner: String) {}
        func connPaneExit(_ id: PaneID, _ code: Int32, kept: Bool, owner: String) {}
        func connGroupCreated(_ meta: GroupMeta, owner: String) {}
        func connGroupMeta(_ meta: GroupMeta, owner: String) {}
        func connGroupExit(_ id: GroupID, owner: String) {}
        func connFocusPane(_ id: PaneID, owner: String) {}
        func connCanvasCommand(_ cmd: CanvasCommand, owner: String) {}
        func connNotice(_ notice: PaneNotify, owner: String) {}
        func connTies(_ ties: [TieMeta], owner: String) {}
        func connTieMeta(_ tie: TieMeta, owner: String) {}
        func connTieExit(_ id: String, owner: String) {}
        func connPeers(_ peers: [PeerInfo], owner: String) {}
        func connPeerState(_ peer: PeerInfo, owner: String) {}
        func connOpenLink(_ req: OpenLink, owner: String) {}
        func connClosed(owner: String) {}
    }

    func testAttachedSessionsTakeASecondHop() throws {
        // "Over there": a gctnet node, and a daemon that says the pane's 3000
        // is its own `there`.
        let keys = NSTemporaryDirectory() + UUID().uuidString
        try FileManager.default.createDirectory(atPath: keys, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: keys) }
        let node = try NetNode(dir: keys, role: .serve)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        server.arguments = ["-l", "127.0.0.1", "\(there)"]
        let served = Pipe()
        server.standardInput = served
        try server.run()
        defer { server.terminate() }
        served.fileHandleForWriting.write(Data("hello from there".utf8))

        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        let far = Conn(fd: pair[1])
        let pane = PaneID()
        var asked: OpenTunnel?
        Thread {
            far.readLoop { frame in
                switch frame.tag {
                case .hello:
                    far.send(tag: .welcome, json: Welcome(panes: []))
                case .openTunnel:
                    asked = frame.decode()
                    far.send(tag: .tunnelReply, json: TunnelReply(reqID: asked?.reqID ?? "", port: self.there))
                default: break
                }
            }
        }.start()

        GCTConfig.sessionOnly.append(GCTRemoteHost(name: "far", ticket: node.ticket))
        defer { GCTConfig.sessionOnly.removeAll { $0.name == "far" } }
        let hub = HostHub()
        let quiet = Quiet()
        let conn = try XCTUnwrap(CanvasConn(remote: pair[0], owner: "far", wants: [.links]))
        hub.adopt(conn, as: "far", delegate: quiet)
        wait { conn.supportsReach }

        let id = hub.localPane(remote: pane, owner: "far")
        var result: Result<UInt16, DialError>?
        hub.reach(id, port: wanted, directly: nil) { result = $0 }
        wait(20) { result != nil }

        let local = try XCTUnwrap(result).get()
        XCTAssertEqual(local, wanted, "the number the pane printed, not the relay's")
        XCTAssertEqual(asked?.id, pane)
        XCTAssertNil(asked?.local, "the far daemon must not take 3000 over there")
        let read = Process()
        let out = Pipe()
        read.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        read.arguments = ["-w", "2", "127.0.0.1", "\(local)"]
        read.standardOutput = out
        read.standardInput = Pipe()
        try read.run()
        XCTAssertEqual(String(decoding: out.fileHandleForReading.readData(ofLength: 16), as: UTF8.self), "hello from there")
        read.terminate()

        hub.forgetPane(id)
        XCTAssertTrue(loopbackFreeSoon(wanted), "closing the pane gives the port back")
        hub.disconnect(owner: "far")
    }
    private let there: UInt16 = 47_921
    private let wanted: UInt16 = 47_922

    private func loopbackFreeSoon(_ port: UInt16) -> Bool {
        for _ in 0..<40 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            p.arguments = ["-z", "127.0.0.1", "\(port)"]
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
            if p.terminationStatus != 0 { return true }
            usleep(50_000)
        }
        return false
    }
}
