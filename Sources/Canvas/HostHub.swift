// HostHub: the canvas's connections to the daemons of every attached session
// ("local" unix socket, plus each attached [host.<name>] over gctnet or ssh).
//
// PaneIDs are only unique per daemon, so the hub maps every (owner, PaneID)
// pair to a stable canvas PaneID and tags each pane's host field: the owner
// label for the daemon's own ptys, the peer name for proxy panes it runs
// elsewhere. Group ids are namespaced the same way.
//
// All CanvasView call sites keep using `hub.`; the hub routes each request
// to the owning connection by pane/group id.

import Foundation
import Common

struct DialError: Error, CustomStringConvertible {
    let description: String
}

final class HostHub {
    weak var view: CanvasView?

    private static let noWelcome = "linked, but no daemon answered (ssh: is gctd on the PATH there?)"

    // This app's network node: dials only, keeps no identity. Made on first
    // use, off-main (it blocks).
    private static let net: NetNode? = {
        do {
            return try NetNode.dialer(relays: PeerConfig.loadRelays())
        } catch {
            NSLog("[gct] network: \(error)")
            return nil
        }
    }()

    // Owner -> live connection. "local" is the unix socket.
    private var conns = [String: CanvasConn]()

    // (owner, remote PaneID) -> local PaneID. Stable for the session:
    // the canvas never reuses a local id once mapped.
    private var paneMap = [String: [PaneID: PaneID]]()
    private var paneOwner = [PaneID: String]()
    // Reverse: local PaneID -> remote PaneID (for outbound requests).
    private var paneRemote = [PaneID: PaneID]()

    // Same for groups: (owner, remote GroupID) <-> local GroupID.
    private var groupMap = [String: [GroupID: GroupID]]()
    private var groupOwner = [GroupID: String]()
    private var groupRemote = [GroupID: GroupID]()

    // MARK: - Connections

    /// Local unix connection. Nil when the daemon isn't reachable.
    func connectLocal(sockPath: String, delegate: CanvasConnDelegate) -> Bool {
        guard let c = CanvasConn(sockPath: sockPath, owner: "local") else { return false }
        c.delegate = delegate
        conns["local"] = c
        c.start()
        return true
    }

    /// Another machine's daemon, by ticket (gctnet) or ssh. Throws why not:
    /// unreachable, bad token, not the daemon the ticket names.
    /// Blocks up to the connect timeout, so off-main callers only.
    static func dial(_ h: GCTRemoteHost) throws -> CanvasConn {
        let fd = try RemoteLink.connect(h.peer, net: net)
        guard let conn = CanvasConn(remote: fd, owner: h.name, wants: h.peer.wants) else {
            throw DialError(description: noWelcome)
        }
        return conn
    }

    // localhost here ─► localhost on a [host.<name>] machine; see Tunnels.
    private static let tunnels = Tunnels(net: { net })

    /// The port on this Mac that reaches `port` as the pane's program sees it.
    ///
    ///   our session       our gctd's answer is already on this Mac
    ///   attached session  its gctd answers with a port over there ─► tunnel to that
    ///
    /// `directly`: the pane's machine, for a daemon too old to ask.
    func reach(_ id: PaneID, port: UInt16, directly host: GCTRemoteHost?,
               done: @escaping (Result<UInt16, DialError>) -> Void) {
        guard let owner = owner(of: id), let (c, remote) = remotePane(id) else {
            done(.failure(DialError(description: PaneFileNote.noDaemon)))
            return
        }
        guard c.supportsReach else {
            tunnel(to: host, port, local: port, for: id, done: done)
            return
        }

        let ours = owner == LocalHost
        let req = OpenTunnel(id: remote, reqID: UUID().uuidString, port: port, local: ours ? port : nil)
        c.openTunnel(req) { [weak self] reply in
            guard let found = reply.port else {
                done(.failure(DialError(description: reply.error ?? PaneFileNote.timedOut)))
                return
            }
            guard !ours else {
                done(.success(found))
                return
            }

            let there = GCTConfig.knownRemotes.first { $0.name == owner }
            self?.tunnel(to: there, found, local: port, for: id, done: done)
        }
    }

    private func tunnel(to host: GCTRemoteHost?, _ port: UInt16, local: UInt16, for id: PaneID,
                        done: @escaping (Result<UInt16, DialError>) -> Void) {
        guard let host else {
            done(.failure(DialError(description: "that machine isn't one of your [host.*]")))
            return
        }

        // Blocks while the tunnel comes up.
        DispatchQueue.global(qos: .userInitiated).async {
            let opened = Result {
                try Self.tunnels.port(to: host.peer, remotePort: port, local: local, holder: id)
            }.mapError { DialError(description: "\($0)") }
            DispatchQueue.main.async { done(opened) }
        }
    }

    /// The pane left its machine (`ports` nil) or stopped serving `ports`.
    /// Only the tunnels this canvas opened; the daemon minds its own.
    func releaseTunnels(_ id: PaneID, ports: Set<UInt16>? = nil) {
        Self.tunnels.release(id, ports: ports)
    }

    func adopt(_ c: CanvasConn, as name: String, delegate: CanvasConnDelegate) {
        c.delegate = delegate
        conns[name] = c
        c.start()
    }

    func disconnect(owner: String) {
        conns.removeValue(forKey: owner)?.close()
    }

    func owners() -> [String] { Array(conns.keys).sorted() }

    func conn(forOwner owner: String) -> CanvasConn? { conns[owner] }

    func owner(of id: PaneID) -> String? { paneOwner[id] }

    func groupOwner(of id: GroupID) -> String? { groupOwner[id] }

    // MARK: - Inbound mapping (daemon ids -> canvas ids)

    /// Map a remote pane meta to canvas space: stable local id + tagged host.
    func inboundPane(_ meta: PaneMeta, owner: String) -> PaneMeta {
        var m = meta
        m.id = localPane(remote: meta.id, owner: owner)
        m.parent = meta.parent.map { localPane(remote: $0, owner: owner) }
        // The session's own ptys read as the owner, not "local"; a proxy
        // pane keeps the peer host its daemon tagged it with.
        if meta.host == LocalHost {
            m.host = owner
        }
        return m
    }

    func inboundGroup(_ meta: GroupMeta, owner: String) -> GroupMeta {
        var g = meta
        let local = localGroup(remote: meta.id, owner: owner)
        g.id = local
        g.members = meta.members.map { localPane(remote: $0, owner: owner) }
        return g
    }

    func inboundTie(_ tie: TieMeta, owner: String) -> TieMeta {
        var t = tie
        t.strands = tie.strands.map {
            TieMeta.Strand(parent: localPane(remote: $0.parent, owner: owner),
                           child: localPane(remote: $0.child, owner: owner), delta: $0.delta)
        }
        return t
    }

    func localPane(remote: PaneID, owner: String) -> PaneID {
        if let hit = paneMap[owner]?[remote] { return hit }
        let fresh = PaneID()
        paneMap[owner, default: [:]][remote] = fresh
        paneOwner[fresh] = owner
        paneRemote[fresh] = remote
        return fresh
    }

    func localGroup(remote: GroupID, owner: String) -> GroupID {
        if let hit = groupMap[owner]?[remote] { return hit }
        let fresh = GroupID()
        groupMap[owner, default: [:]][remote] = fresh
        groupOwner[fresh] = owner
        groupRemote[fresh] = remote
        return fresh
    }

    /// Translate a canvas group id to the remote id for `owner`
    /// (for CreatePane.joinGroup). Nil when the group isn't owned there.
    func remoteGroupID(_ local: GroupID, owner: String) -> GroupID? {
        guard groupOwner[local] == owner else { return nil }
        return groupRemote[local]
    }

    /// Forget a pane mapping on exit/close (ids never reused mid-session,
    /// but the tables shouldn't grow stale owners forever).
    func forgetPane(_ local: PaneID) {
        releaseTunnels(local)
        guard let owner = paneOwner[local], let remote = paneRemote[local] else { return }
        paneMap[owner]?.removeValue(forKey: remote)
        paneOwner.removeValue(forKey: local)
        paneRemote.removeValue(forKey: local)
    }

    func forgetGroup(_ local: GroupID) {
        guard let owner = groupOwner[local], let remote = groupRemote[local] else { return }
        groupMap[owner]?.removeValue(forKey: remote)
        groupOwner.removeValue(forKey: local)
        groupRemote.removeValue(forKey: local)
    }

    /// Drop every mapping for an owner (reconnect Door: fresh welcome
    /// re-maps; stale panes are removed by the view first).
    func forgetOwner(_ owner: String) {
        for local in paneMap[owner]?.values ?? [:].values {
            paneOwner.removeValue(forKey: local)
            paneRemote.removeValue(forKey: local)
        }
        paneMap.removeValue(forKey: owner)
        for local in groupMap[owner]?.values ?? [:].values {
            groupOwner.removeValue(forKey: local)
            groupRemote.removeValue(forKey: local)
        }
        groupMap.removeValue(forKey: owner)
    }

    // MARK: - Outbound routing (canvas ids -> owning conn + remote ids)

    private func remotePane(_ local: PaneID) -> (CanvasConn, PaneID)? {
        guard let owner = paneOwner[local], let remote = paneRemote[local],
              let c = conns[owner] else { return nil }
        return (c, remote)
    }

    // The id the owning daemon knows the pane by.
    func daemonID(of local: PaneID) -> PaneID? {
        remotePane(local)?.1
    }

    private func remoteGroup(_ local: GroupID) -> (CanvasConn, GroupID)? {
        guard let owner = groupOwner[local], let remote = groupRemote[local],
              let c = conns[owner] else { return nil }
        return (c, remote)
    }

    // Every method mirrors CanvasConn, translated to the owner + remote id.
    // Unknown ids (stale views mid-reconnect) are dropped silently.

    func createPane(_ req: CreatePane, owner: String) {
        // A parent only means something on the daemon that owns it.
        var out = req
        out.parent = req.parent.flatMap { paneOwner[$0] == owner ? paneRemote[$0] : nil }
        conns[owner]?.createPane(out)
    }

    func attachPane(_ req: AttachPane) {
        guard let (c, remote) = remotePane(req.id) else { return }
        var out = req
        out.id = remote
        c.attachPane(out)
    }

    func resizePane(_ req: ResizePane) {
        guard let (c, remote) = remotePane(req.id) else { return }
        var out = req
        out.id = remote
        c.resizePane(out)
    }

    func closePane(_ id: PaneID) {
        guard let (c, remote) = remotePane(id) else { return }
        c.closePane(remote)
    }

    func renamePane(_ req: RenamePane) {
        guard let (c, remote) = remotePane(req.id) else { return }
        c.renamePane(RenamePane(id: remote, name: req.name))
    }

    func movePane(_ req: MovePane) {
        guard let (c, remote) = remotePane(req.id) else { return }
        var move = req
        move.id = remote
        c.movePane(move)
    }

    /// One batch per owning daemon; each daemon only sees its own panes.
    func arrangePanes(_ moves: [PaneRect]) {
        var batches = [String: [PaneRect]]()
        for m in moves {
            guard let owner = paneOwner[m.id], let remote = paneRemote[m.id] else { continue }
            batches[owner, default: []].append(PaneRect(id: remote, rect: m.rect))
        }
        for (owner, batch) in batches {
            conns[owner]?.arrangePanes(ArrangePanes(moves: batch))
        }
    }

    func peerRetry(_ name: String, owner: String) {
        conns[owner]?.peerRetry(name)
    }

    func setLayoutPolicy(_ p: LayoutPolicy, owner: String) {
        conns[owner]?.setLayoutPolicy(p)
    }

    func paneCwd(_ req: PaneCwd) {
        guard let (c, remote) = remotePane(req.id) else { return }
        c.paneCwd(PaneCwd(id: remote, cwd: req.cwd))
    }

    /// A file to (`put`) or from (`get`) the machine the pane runs on,
    /// through the daemon that owns it. `done` runs on main, once.
    func paneFile(_ id: PaneID, _ op: FileOp, path: String, data: Data? = nil, offset: UInt64? = nil,
                  done: @escaping (FileReply) -> Void) {
        let reqID = UUID().uuidString
        guard let (c, remote) = remotePane(id) else {
            done(FileReply(reqID: reqID, error: PaneFileNote.noDaemon))
            return
        }

        c.paneFile(PaneFile(id: remote, reqID: reqID, op: op, path: path, data: data, offset: offset),
                   done: done)
    }

    func reportEvent(_ e: PaneEvent) {
        guard let id = e.id, let (c, remote) = remotePane(id) else { return }

        var out = e
        out.id = remote
        c.reportEvent(out)
    }

    func setFloating(_ req: SetFloating) {
        guard let (c, remote) = remotePane(req.id) else { return }
        c.setFloating(SetFloating(id: remote, floating: req.floating,
                                  allowOverlap: req.allowOverlap, gap: req.gap))
    }

    // The pane's daemon is new enough to lock panes to the screen.
    func supportsHud(_ id: PaneID) -> Bool {
        remotePane(id)?.0.supportsHud ?? false
    }

    func setHud(_ req: SetHud) {
        guard let (c, remote) = remotePane(req.id) else { return }
        c.setHud(SetHud(id: remote, hud: req.hud, rect: req.rect))
    }

    func sendInput(_ id: PaneID, _ data: Data) {
        guard let (c, remote) = remotePane(id) else { return }
        c.sendInput(remote, data)
    }

    /// Groups are same-owner only: refuse mixed membership canvas-side
    /// (the daemons each own disjoint layout worlds; a cross-host group
    /// would arbitrate against half its members on each side).
    func createGroup(_ req: CreateGroup, owner: String) -> GroupID? {
        guard let c = conns[owner] else { return nil }
        let remotes = req.members.compactMap { local -> PaneID? in
            guard paneOwner[local] == owner else { return nil }
            return paneRemote[local]
        }
        guard remotes.count == req.members.count, remotes.count >= 1 else { return nil }
        c.createGroup(CreateGroup(name: req.name, color: req.color, members: remotes))
        return nil // id arrives via groupCreated broadcast (mapped inbound)
    }

    func updateGroup(_ req: UpdateGroup) {
        guard let (c, remote) = remoteGroup(req.id) else { return }
        let owner = groupOwner[req.id]
        let remotes = req.members.compactMap { local -> PaneID? in
            guard paneOwner[local] == owner else { return nil }
            return paneRemote[local]
        }
        guard remotes.count == req.members.count else { return }
        c.updateGroup(UpdateGroup(id: remote, name: req.name,
                                  color: req.color, members: remotes))
    }

    func deleteGroup(_ id: GroupID) {
        guard let (c, remote) = remoteGroup(id) else { return }
        c.deleteGroup(remote)
    }

    /// Ties are same-owner only, like groups: a tie across daemons has no
    /// daemon to keep it. Returns the owner it went to; nil = it stays
    /// this canvas's own.
    func setTie(_ tie: TieMeta) -> String? {
        let panes = tie.strands.flatMap { [$0.parent, $0.child] }
        guard let owner = panes.first.flatMap({ paneOwner[$0] }),
              panes.allSatisfy({ paneOwner[$0] == owner }), let c = conns[owner] else { return nil }

        var out = tie
        out.strands = tie.strands.compactMap { st in
            guard let p = paneRemote[st.parent], let ch = paneRemote[st.child] else { return nil }
            return TieMeta.Strand(parent: p, child: ch, delta: st.delta)
        }
        guard out.strands.count == tie.strands.count else { return nil }

        c.setTie(out)
        return owner
    }

    func removeTie(_ id: String, owner: String) {
        conns[owner]?.removeTie(id)
    }

    func moveGroup(_ req: MoveGroup) {
        guard let (c, remote) = remoteGroup(req.id) else { return }
        c.moveGroup(MoveGroup(id: remote, dx: req.dx, dy: req.dy,
                              allowOverlap: req.allowOverlap, gap: req.gap))
    }
}
