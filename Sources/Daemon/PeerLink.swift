// One outbound link from this daemon to a peer gctd ([host.<name>]).
//
//   canvas ─► local gctd ─► RemotePane ─► PeerLink ──gctnet/ssh──► peer gctd ─► guest pty
//   canvas ◄─ local ring ◄─ peerOutput ◄──────────────────────┘
//
// The link is a plain gctd client that says who it is (Hello.owner), so the
// peer hands it guest panes and nothing of its own session. It redials with
// backoff for as long as the host stays configured, and reports up/down to
// the delegate; deciding what a drop means for panes is the delegate's job.

import Foundation
import Common

enum PeerOutput {
    case live, replay
}

enum PeerError: Error, CustomStringConvertible {
    case offline
    case timeout
    case rejected(String)

    var description: String {
        switch self {
        case .offline: return "host is offline"
        case .timeout: return "host did not answer"
        case .rejected(let why): return why
        }
    }
}

protocol PeerLinkDelegate: AnyObject {
    func peerUp(_ link: PeerLink, welcome: Welcome)
    func peerDown(_ link: PeerLink)
    func peerOutput(_ link: PeerLink, id: PaneID, data: Data, source: PeerOutput)
    func peerMeta(_ link: PeerLink, meta: PaneMeta)
    func peerExit(_ link: PeerLink, id: PaneID, code: Int32)
    func peerLink(_ link: PeerLink, _ req: OpenLink)
}

typealias PeerCreated = (Result<PaneMeta, PeerError>) -> Void
typealias PeerFileDone = (FileReply) -> Void
typealias PeerTunnelDone = (TunnelReply) -> Void

final class PeerLink: @unchecked Sendable {
    let host: PeerHost
    weak var delegate: PeerLinkDelegate?

    private let ownerID: String
    private let net: NetNode?
    private let lock = NSLock()  // guards conn, linkUp, pending
    private var conn: Conn?
    private var linkUp = false
    private var claimed = false  // creates wait for the claim: the host reaps guests it lists as unclaimed
    private var pending = [(reqID: String, done: PeerCreated)]()
    private var fileWaits = [String: PeerFileDone]()  // by reqID; under `lock` too
    private var tunnelWaits = [String: PeerTunnelDone]()  // the same
    private var peerVersion: UInt16 = 0  // from its welcome; under `lock`

    // Run-loop control, under its own condition so a nap can be cut short.
    private let wake = NSCondition()
    private var halted = false
    private var retryRequested = false

    // Writes go through one serial queue: a stalled socket never blocks the
    // thread that asked, and keystrokes keep their order.
    private let outbox: DispatchQueue

    private static let minRetry: TimeInterval = 2
    private static let maxRetry: TimeInterval = 60
    private static let handshakeTimeout = 10
    private static let createTimeout: TimeInterval = 15
    private static let fileTimeout: TimeInterval = 60
    private static let tunnelTimeout: TimeInterval = 20

    init(host: PeerHost, ownerID: String, net: NetNode?) {
        self.host = host
        self.ownerID = ownerID
        self.net = net
        self.outbox = DispatchQueue(label: "gctd.peer.\(host.name)")
    }

    var isUp: Bool {
        lock.lock(); defer { lock.unlock() }
        return linkUp
    }

    func start() {
        Thread(block: { [self] in run() }).start()
    }

    func stop() {
        wake.lock()
        halted = true
        wake.broadcast()
        wake.unlock()

        lock.lock()
        let c = conn
        lock.unlock()
        c?.close()
    }

    /// Cut the backoff short and dial now.
    func retryNow() {
        wake.lock()
        retryRequested = true
        wake.broadcast()
        wake.unlock()
    }

    // MARK: Requests (all non-blocking; dropped while the link is down)

    func create(_ req: CreatePane, done: @escaping PeerCreated) {
        let reqID = UUID().uuidString
        var out = req
        out.reqID = reqID
        out.host = nil

        lock.lock()
        guard linkUp, claimed else {
            lock.unlock()
            done(.failure(.offline))
            return
        }
        pending.append((reqID, done))
        lock.unlock()

        send(.createPane, out)
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.createTimeout) { [weak self] in
            self?.resolve(reqID, .failure(.timeout))
        }
    }

    func attach(_ id: PaneID, grid: TerminalGrid) {
        send(.attachPane, AttachPane(id: id, grid: grid))
    }

    func resize(_ id: PaneID, grid: TerminalGrid) {
        send(.resizePane, ResizePane(id: id, grid: grid))
    }

    func close(_ id: PaneID) {
        send(.closePane, PaneRef(id: id))
    }

    // A file to or from a guest's machine. `done` runs once: the reply, the
    // link dropping, or the timeout, whichever is first.
    func file(_ req: PaneFile, done: @escaping PeerFileDone) {
        let reqID = req.reqID

        lock.lock()
        guard linkUp else {
            lock.unlock()
            done(FileReply(reqID: reqID, error: PeerError.offline.description))
            return
        }
        fileWaits[reqID] = done
        lock.unlock()

        send(.paneFile, req)
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.fileTimeout) { [weak self] in
            self?.settle(FileReply(reqID: reqID, error: PeerError.timeout.description))
        }
    }

    // A port on the peer's localhost that is `req.port` to the guest's program.
    func tunnel(_ req: OpenTunnel, done: @escaping PeerTunnelDone) {
        let reqID = req.reqID

        lock.lock()
        guard linkUp else {
            lock.unlock()
            done(TunnelReply(reqID: reqID, error: PeerError.offline.description))
            return
        }
        // An older peer hangs up on the tag. It has no typed ssh to see
        // through either, so the port is its own.
        guard peerVersion >= ReachProtoVersion else {
            lock.unlock()
            done(TunnelReply(reqID: reqID, port: req.port))
            return
        }
        tunnelWaits[reqID] = done
        lock.unlock()

        send(.openTunnel, req)
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.tunnelTimeout) { [weak self] in
            self?.settle(TunnelReply(reqID: reqID, error: PeerError.timeout.description))
        }
    }

    private func settle(_ reply: TunnelReply) {
        lock.lock()
        let done = tunnelWaits.removeValue(forKey: reply.reqID)
        lock.unlock()

        guard let done else { return }

        DispatchQueue.global().async { done(reply) }
    }

    // Off the read thread: the callback writes to a UI client.
    private func settle(_ reply: FileReply) {
        lock.lock()
        let done = fileWaits.removeValue(forKey: reply.reqID)
        lock.unlock()

        guard let done else { return }

        DispatchQueue.global().async { done(reply) }
    }

    func claim(_ ids: [PaneID]) {
        send(.claimGuests, GuestClaim(ids: ids))

        lock.lock()
        claimed = true
        lock.unlock()
    }

    func input(_ id: PaneID, _ data: Data) {
        guard let c = liveConn() else { return }

        outbox.async { _ = c.sendData(tag: .inputPane, paneID: id, data: data) }
    }

    private func send(_ tag: MsgTag, _ json: some Codable & Sendable) {
        guard let c = liveConn() else { return }

        outbox.async { _ = c.send(tag: tag, json: json) }
    }

    private func liveConn() -> Conn? {
        lock.lock(); defer { lock.unlock() }
        return linkUp ? conn : nil
    }

    // MARK: Run loop

    private var isHalted: Bool {
        wake.lock(); defer { wake.unlock() }
        return halted
    }

    private func run() {
        var delay = Self.minRetry
        var reachable = false

        while !isHalted {
            let dialed = dial()
            if dialed == nil, reachable {
                log("peer \(host.name) unreachable (retrying)")
            }
            reachable = dialed != nil

            if let (c, welcome) = dialed {
                delay = Self.minRetry
                serve(c, welcome)
            }

            nap(delay)
            delay = min(delay * 2, Self.maxRetry)
        }
    }

    private func nap(_ seconds: TimeInterval) {
        wake.lock(); defer { wake.unlock() }
        let deadline = Date().addingTimeInterval(seconds)
        while !retryRequested, !halted, Date() < deadline {
            _ = wake.wait(until: deadline)
        }
        retryRequested = false
    }

    // Connect, say hello as a peer, and wait for the welcome. Nil on any
    // failure (down, bad token, speaks too old a protocol).
    private func dial() -> (Conn, Welcome)? {
        let fd: Int32
        do {
            fd = try RemoteLink.connect(host, net: net)
        } catch {
            log("peer \(host.name): \(error)")
            return nil
        }

        let c = Conn(fd: fd)
        _ = c.send(tag: .hello, json: Hello(owner: ownerID, wants: host.wants))
        // A port that accepts but never answers must not park this thread.
        c.setReadTimeout(Self.handshakeTimeout)
        var first = c.readFrame()
        while let f = first, f.tag != .welcome, f.tag != .errorReply {
            first = c.readFrame()
        }
        c.setReadTimeout(0)

        guard let first, first.tag == .welcome, let w: Welcome = first.decode() else {
            c.close()
            return nil
        }
        guard w.version >= PeerProtoVersion else {
            log("peer \(host.name) speaks proto \(w.version), need \(PeerProtoVersion)")
            c.close()
            return nil
        }
        return (c, w)
    }

    // Up from the welcome until the socket drops.
    private func serve(_ c: Conn, _ welcome: Welcome) {
        lock.lock()
        conn = c
        peerVersion = welcome.version
        linkUp = true
        lock.unlock()

        log("peer \(host.name) up")
        delegate?.peerUp(self, welcome: welcome)
        c.readLoop { [weak self] frame in self?.handle(frame) }

        lock.lock()
        conn = nil
        linkUp = false
        claimed = false
        let dropped = pending
        pending.removeAll()
        let unanswered = fileWaits
        fileWaits.removeAll()
        let unopened = tunnelWaits
        tunnelWaits.removeAll()
        lock.unlock()

        c.close()
        for p in dropped {
            p.done(.failure(.offline))
        }
        for (reqID, done) in unanswered {
            done(FileReply(reqID: reqID, error: PeerError.offline.description))
        }
        for (reqID, done) in unopened {
            done(TunnelReply(reqID: reqID, error: PeerError.offline.description))
        }
        log("peer \(host.name) down")
        delegate?.peerDown(self)
    }

    private func handle(_ frame: Frame) {
        switch frame.tag {
        case .paneCreated:
            guard let m: PaneCreated = frame.decode(), let reqID = m.reqID else { return }
            // Timed out already: nobody owns this guest, don't leave its shell running.
            if !resolve(reqID, .success(m.meta)) {
                close(m.meta.id)
            }
        case .fileReply:
            guard let r: FileReply = frame.decode() else { return }
            settle(r)
        case .tunnelReply:
            guard let r: TunnelReply = frame.decode() else { return }
            settle(r)
        case .linkRelay:
            guard let r: OpenLink = frame.decode() else { return }
            delegate?.peerLink(self, r)
        case .errorReply:
            guard let e: ErrorReply = frame.decode(), let reqID = e.reqID else { return }
            resolve(reqID, .failure(.rejected(e.message)))
        case .outputPane:
            guard let id = frame.paneID else { return }
            delegate?.peerOutput(self, id: id, data: frame.data, source: .live)
        case .replayPane:
            guard let id = frame.paneID else { return }
            delegate?.peerOutput(self, id: id, data: frame.data, source: .replay)
        case .paneMeta:
            guard let m: PaneMeta = frame.decode() else { return }
            delegate?.peerMeta(self, meta: m)
        case .paneExit:
            guard let e: PaneExit = frame.decode() else { return }
            delegate?.peerExit(self, id: e.id, code: e.code)
        default:
            break
        }
    }

    // Answer a create once; later duplicates (timeout vs reply) are no-ops.
    // Off the read thread: the callback may block on UI-client writes.
    // False when nothing was waiting for it.
    @discardableResult
    private func resolve(_ reqID: String, _ result: Result<PaneMeta, PeerError>) -> Bool {
        lock.lock()
        let hit = pending.firstIndex { $0.reqID == reqID }.map { pending.remove(at: $0) }
        lock.unlock()

        guard let hit else { return false }

        DispatchQueue.global().async { hit.done(result) }
        return true
    }
}
