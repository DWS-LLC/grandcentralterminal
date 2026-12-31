// UI-side connection to gctd. All delegate callbacks arrive on main.

import Foundation
import Common

/// Live pty bytes vs the daemon's ring snapshot sent on attach.
enum OutputSource {
    case live, replay
}

protocol CanvasConnDelegate: AnyObject {
    func connWelcome(_ panes: [PaneMeta], _ groups: [GroupMeta], owner: String)
    func connPaneCreated(_ meta: PaneMeta, owner: String)
    func connPaneMeta(_ meta: PaneMeta, owner: String)
    func connOutput(_ id: PaneID, _ data: Data, source: OutputSource, owner: String)
    func connPaneExit(_ id: PaneID, _ code: Int32, kept: Bool, owner: String)
    func connGroupCreated(_ meta: GroupMeta, owner: String)
    func connGroupMeta(_ meta: GroupMeta, owner: String)
    func connGroupExit(_ id: GroupID, owner: String)
    func connFocusPane(_ id: PaneID, owner: String)
    func connCanvasCommand(_ cmd: CanvasCommand, owner: String)
    func connNotice(_ notice: PaneNotify, owner: String)
    func connTies(_ ties: [TieMeta], owner: String)
    func connTieMeta(_ tie: TieMeta, owner: String)
    func connTieExit(_ id: String, owner: String)
    func connPeers(_ peers: [PeerInfo], owner: String)
    func connPeerState(_ peer: PeerInfo, owner: String)
    func connOpenLink(_ req: OpenLink, owner: String)
    func connClosed(owner: String)
}

final class CanvasConn: @unchecked Sendable {
    weak var delegate: CanvasConnDelegate?
    private let conn: Conn
    // Owner label for pane routing ("local" or the remote host name).
    // The hub tags every inbound meta with it; see HostHub.
    let owner: String
    private let wants: Set<ClientWant>
    // Daemon protocol revision, learned from its welcome (old daemons: 1).
    private var peerVersion: UInt16 = 1

    init?(sockPath: String, owner: String = "local") {
        let fd = connectUnixSocket(sockPath)
        guard fd >= 0 else { return nil }
        conn = Conn(fd: fd)
        self.owner = owner
        wants = [.links]
    }

    // Another machine's daemon, over a link RemoteLink already made: gctnet
    // checked the token, or ssh checked you. Takes the fd either way.
    init?(remote fd: Int32, owner: String, wants: Set<ClientWant>) {
        conn = Conn(fd: fd)
        self.owner = owner
        self.wants = wants
        _ = conn.send(tag: .hello, json: Hello(wants: wants))
        // Gate early: no welcome, no session.
        // Don't block long — the read thread reports connClosed on drop.
        // Broadcasts can beat the welcome (the daemon joins us before
        // building it); the welcome supersedes them, so skip ahead.
        // Bounded: a link that opens but never answers (ssh still asking,
        // wedged gctd) would otherwise park the dial thread forever.
        conn.setReadTimeout(Self.handshakeTimeout)
        var first = conn.readFrame()
        while let f = first, f.tag != .welcome, f.tag != .paneList, f.tag != .errorReply {
            first = conn.readFrame()
        }
        conn.setReadTimeout(0)

        // EOF or timeout (failed ssh hop, silent peer): reject it.
        guard let first, first.tag == .welcome || first.tag == .paneList,
              let _: Welcome = first.decode() else {
            conn.close()
            return nil
        }
        pendingWelcome = first
    }

    // Covers ssh's auth, not just a direct round-trip.
    private static let handshakeTimeout = 10

    // File requests awaiting their reply, by reqID. Main thread only.
    private var fileWaits = [String: (FileReply) -> Void]()
    private var tunnelWaits = [String: (TunnelReply) -> Void]()
    private static let fileTimeout: TimeInterval = 90
    private static let tunnelTimeout: TimeInterval = 30
    private static let staleDaemon = "this daemon is too old for files: relaunch it"
    private static let hungUp = "the daemon hung up"

    // First frame already consumed by the gate above; start() emits
    // it before entering the read loop.
    private var pendingWelcome: Frame?

    // Silence the delegate first: the read thread's EOF would otherwise
    // report connClosed for an owner that may already have a fresh conn.
    func close() {
        delegate = nil
        conn.close()
        failFileWaits()
    }

    private func failFileWaits() {
        let waits = fileWaits
        fileWaits.removeAll()
        for (reqID, done) in waits {
            done(FileReply(reqID: reqID, error: Self.hungUp))
        }

        let unopened = tunnelWaits
        tunnelWaits.removeAll()
        for (reqID, done) in unopened {
            done(TunnelReply(reqID: reqID, error: Self.hungUp))
        }
    }

    func start() {
        _ = conn.send(tag: .hello, json: Hello(version: ProtoVersion, wants: wants))
        Thread(block: { [weak self] in
            guard let self else { return }
            if let first = self.pendingWelcome {
                self.pendingWelcome = nil
                let f = first
                DispatchQueue.main.async { self.handle(f) }
            }
            self.conn.readLoop { frame in
                // A chunk is a megabyte of base64: decoded here, not on main.
                if frame.tag == .fileReply {
                    guard let r: FileReply = frame.decode() else { return }
                    DispatchQueue.main.async { self.fileWaits.removeValue(forKey: r.reqID)?(r) }
                    return
                }
                DispatchQueue.main.async {
                    self.handle(frame)
                }
            }
            DispatchQueue.main.async { [weak self] in guard let self else { return }; self.failFileWaits(); self.delegate?.connClosed(owner: self.owner) }
        }).start()
    }

    private func handle(_ frame: Frame) {
        switch frame.tag {
        case .welcome, .paneList:
            if let w: Welcome = frame.decode() {
                peerVersion = w.version
                delegate?.connWelcome(w.panes, w.groups, owner: owner)
                delegate?.connTies(w.ties, owner: owner)
                delegate?.connPeers(w.peers, owner: owner)
            }
        case .paneCreated:
            if let m: PaneCreated = frame.decode() { delegate?.connPaneCreated(m.meta, owner: owner) }
        case .paneMeta:
            if let m: PaneMeta = frame.decode() { delegate?.connPaneMeta(m, owner: owner) }
        case .outputPane:
            if let id = frame.paneID { delegate?.connOutput(id, frame.data, source: .live, owner: owner) }
        case .replayPane:
            if let id = frame.paneID { delegate?.connOutput(id, frame.data, source: .replay, owner: owner) }
        case .paneExit:
            if let e: PaneExit = frame.decode() { delegate?.connPaneExit(e.id, e.code, kept: e.kept, owner: owner) }
        case .groupCreated:
            if let m: GroupCreated = frame.decode() { delegate?.connGroupCreated(m.meta, owner: owner) }
        case .groupMeta:
            if let m: GroupMeta = frame.decode() { delegate?.connGroupMeta(m, owner: owner) }
        case .groupExit:
            if let e: GroupRef = frame.decode() { delegate?.connGroupExit(e.id, owner: owner) }
        case .paneDump:
            break // agent-CLI only; the canvas never requests dumps
        case .paneFocus:
            if let r: PaneRef = frame.decode() { delegate?.connFocusPane(r.id, owner: owner) }
        case .canvasRelay:
            if let c: CanvasCommand = frame.decode() { delegate?.connCanvasCommand(c, owner: owner) }
        case .paneNotice:
            if let n: PaneNotify = frame.decode() { delegate?.connNotice(n, owner: owner) }
        case .tieMeta:
            if let t: TieMeta = frame.decode() { delegate?.connTieMeta(t, owner: owner) }
        case .tieExit:
            if let r: TieRef = frame.decode() { delegate?.connTieExit(r.id, owner: owner) }
        case .peerState:
            if let p: PeerInfo = frame.decode() { delegate?.connPeerState(p, owner: owner) }
        case .tunnelReply:
            if let r: TunnelReply = frame.decode() { tunnelWaits.removeValue(forKey: r.reqID)?(r) }
        case .linkRelay:
            if let r: OpenLink = frame.decode() { delegate?.connOpenLink(r, owner: owner) }
        default:
            break
        }
    }

    // An old daemon would ignore `host` and open the pane locally instead.
    func createPane(_ req: CreatePane) {
        guard req.host == nil || peerVersion >= PeerProtoVersion else { return }
        guard req.hud == nil || supportsHud else { return }
        conn.send(tag: .createPane, json: req)
    }
    func attachPane(_ req: AttachPane) { conn.send(tag: .attachPane, json: req) }
    func resizePane(_ req: ResizePane) { conn.send(tag: .resizePane, json: req) }
    func closePane(_ id: PaneID) { conn.send(tag: .closePane, json: PaneRef(id: id)) }
    func renamePane(_ req: RenamePane) { conn.send(tag: .renamePane, json: req) }
    func movePane(_ req: MovePane) { conn.send(tag: .movePane, json: req) }
    // An old daemon drops the connection on an unknown tag, so it gets one
    // movePane per pane instead.
    func arrangePanes(_ req: ArrangePanes) {
        guard peerVersion >= ArrangeProtoVersion else {
            for m in req.moves {
                movePane(MovePane(id: m.id, rect: m.rect, allowOverlap: true, gap: 0))
            }
            return
        }
        conn.send(tag: .arrangePanes, json: req)
    }
    // Old daemons drop the connection on an unknown tag; they just keep
    // placing CLI panes flush.
    func setLayoutPolicy(_ p: LayoutPolicy) {
        guard peerVersion >= LayoutProtoVersion else { return }
        conn.send(tag: .layoutPolicy, json: p)
    }
    func peerRetry(_ name: String) {
        guard peerVersion >= PeerProtoVersion else { return }
        conn.send(tag: .peerRetry, json: PeerRef(name: name))
    }
    // Old daemons drop the connection on an unknown tag; no scripts there anyway.
    func reportEvent(_ e: PaneEvent) {
        guard peerVersion >= EventProtoVersion else { return }
        conn.send(tag: .reportEvent, json: e)
    }
    func paneCwd(_ req: PaneCwd) { conn.send(tag: .paneCwd, json: req) }

    // A file to or from the pane's machine. `done` runs on main, once: the
    // reply, the daemon hanging up, or the timeout. An old daemon drops the
    // connection on an unknown tag, so it is refused here.
    func paneFile(_ req: PaneFile, done: @escaping (FileReply) -> Void) {
        assert(Thread.isMainThread)
        guard peerVersion >= FileProtoVersion else {
            done(FileReply(reqID: req.reqID, error: Self.staleDaemon))
            return
        }

        fileWaits[req.reqID] = done
        // Encoding 16 MiB as base64 is not for the main thread.
        DispatchQueue.global(qos: .userInitiated).async { [conn] in
            _ = conn.send(tag: .paneFile, json: req)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.fileTimeout) { [weak self] in
            self?.fileWaits.removeValue(forKey: req.reqID)?(
                FileReply(reqID: req.reqID, error: PaneFileNote.timedOut))
        }
    }

    // An old daemon drops the connection on an unknown tag.
    var supportsReach: Bool { peerVersion >= ReachProtoVersion }

    // A port on the daemon's localhost that reaches the pane's. `done` runs on
    // main, once, like paneFile's.
    func openTunnel(_ req: OpenTunnel, done: @escaping (TunnelReply) -> Void) {
        assert(Thread.isMainThread)
        tunnelWaits[req.reqID] = done
        conn.send(tag: .openTunnel, json: req)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.tunnelTimeout) { [weak self] in
            self?.tunnelWaits.removeValue(forKey: req.reqID)?(
                TunnelReply(reqID: req.reqID, error: PaneFileNote.timedOut))
        }
    }
    func setFloating(_ req: SetFloating) { conn.send(tag: .setFloating, json: req) }
    // An old daemon drops the connection on an unknown tag.
    var supportsHud: Bool { peerVersion >= HudProtoVersion }
    func setHud(_ req: SetHud) {
        guard supportsHud else { return }
        conn.send(tag: .setHud, json: req)
    }
    func sendInput(_ id: PaneID, _ data: Data) {
        conn.sendData(tag: .inputPane, paneID: id, data: data)
    }
    func createGroup(_ req: CreateGroup) { conn.send(tag: .createGroup, json: req) }
    func updateGroup(_ req: UpdateGroup) { conn.send(tag: .updateGroup, json: req) }
    func deleteGroup(_ id: GroupID) { conn.send(tag: .deleteGroup, json: GroupRef(id: id)) }
    func moveGroup(_ req: MoveGroup) { conn.send(tag: .moveGroup, json: req) }

    // Old daemons don't know ties: the tie stays this canvas's own.
    func setTie(_ tie: TieMeta) {
        guard peerVersion >= TieProtoVersion else { return }
        conn.send(tag: .setTie, json: tie)
    }
    func removeTie(_ id: String) {
        guard peerVersion >= TieProtoVersion else { return }
        conn.send(tag: .removeTie, json: TieRef(id: id))
    }
}
