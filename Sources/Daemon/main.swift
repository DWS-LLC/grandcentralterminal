// gctd — headless daemon owning pane PTYs.
//
// With no subcommand it serves (single instance via pid file). With one it
// acts as a control CLI against the running daemon over the unix socket —
// this is the agent/harness surface: open a pane next to the working one,
// send it keys, read its scrollback, group it, close it. GCT_SOCK selects
// the daemon (panes inherit it, so in-pane `gctd` calls just work);
// --sock overrides it explicitly. --remote=<ticket or [host] name> targets
// another machine's daemon over gctnet instead.
//
// Cross-platform: serves on macOS (unix socket, .app-bundled) and Linux
// (unix socket + optional TCP). Paths honor $HOME first (agentHome-style:
// NSHomeDirectory ignores $HOME), GCT_HOME overrides the base dir
// outright; on Linux the base is ~/.config/gct (XDG-style), on macOS the
// Application Support dir.

import Foundation
import Common

func log(_ s: String) {
    FileHandle.standardError.write(Data("[gctd] \(s)\n".utf8))
}

func die(_ s: String, _ code: CLIExit = .failed) -> Never {
    FileHandle.standardError.write(Data("gctd: \(s)\n".utf8))
    exit(code.rawValue)
}

// Portable home: $HOME first (agents/sandboxes override it), passwd
// fallback. NSHomeDirectory() ignores $HOME.
func daemonHome() -> String {
    if let h = ProcessInfo.processInfo.environment["HOME"], !h.isEmpty { return h }
    return NSHomeDirectory()
}

// Base dir for daemon state: GCT_HOME wins outright; else platform
// default (macOS Application Support, Linux ~/.config/gct).
func daemonBaseDir() -> String {
    if let b = ProcessInfo.processInfo.environment["GCT_HOME"], !b.isEmpty { return b }
    let home = daemonHome()
#if os(Linux)
    return home + "/.config/gct"
#else
    return (home as NSString)
        .appendingPathComponent("Library/Application Support/Grand Central Terminal")
#endif
}

let supportDir = daemonBaseDir()
// Test/bench isolation: point a daemon at scratch paths without touching the
// live instance. Unset (normal use) = current defaults.
let env = ProcessInfo.processInfo.environment
var sockPath = env["GCT_SOCK"] ?? supportDir + "/daemon.sock"
let statePath = env["GCT_STATE"] ?? supportDir + "/state.json"
let pidPath = env["GCT_PID"] ?? supportDir + "/daemon.pid"
// Network serve: --port=N (or GCT_PORT) puts this daemon on gctnet: iroh on
// UDP N, plus a relay for everyone on --relay=M (GCT_RELAY, default 7422,
// "off" for none) advertised as --relay-host=a,b (GCT_RELAY_HOST, default
// this machine's IPv4 addresses). --token=.. (or GCT_TOKEN) gates it; see
// TokenStore for the saved one. --web=N (GCT_WEB) opens the browser door on
// TCP N, self-signed unless --web-cert/--web-key (GCT_WEB_CERT/_KEY) name PEMs.
let defaultRelayPort: UInt16 = 7422
let relayOff = "off"
var tcpPort: UInt16? {
    if let p = env["GCT_PORT"], let n = UInt16(p), n > 0 { return n }
    return nil
}
// CLI target: --remote=<ticket|[host.<name>]> (or GCT_REMOTE) routes
// subcommands to that daemon instead of the local socket.
var remoteTarget: String? {
    env["GCT_REMOTE"]
}

var args = Array(CommandLine.arguments.dropFirst())
// Early flags applying to every subcommand (serve + CLI), as --flag=v or
// --flag v: --sock, --remote, --token, --port, --relay, --relay-host.
var cliToken: String?
var cliRemote: String? = remoteTarget
var servePort: UInt16? = tcpPort
var relaySetting: String? = env["GCT_RELAY"]
var relayHosts: String = env["GCT_RELAY_HOST"] ?? ""
var webPort: UInt16? = env["GCT_WEB"].flatMap { UInt16($0) }
var webCert: String = env["GCT_WEB_CERT"] ?? ""
var webKey: String = env["GCT_WEB_KEY"] ?? ""

// Takes --name=v or --name v off args; nil when absent.
func takeFlag(_ name: String) -> String? {
    var found: String?
    var i = 0
    while i < args.count {
        if args[i] == "--" + name, i + 1 < args.count {
            found = args[i + 1]
            args.remove(at: i + 1); args.remove(at: i)
        } else if args[i].hasPrefix("--\(name)=") {
            found = String(args[i].dropFirst(name.count + 3))
            args.remove(at: i)
        } else {
            i += 1
        }
    }
    return found
}

if let v = takeFlag("sock") { sockPath = v }
if let v = takeFlag("remote") { cliRemote = v }
if let v = takeFlag("token") { cliToken = v }
if let v = takeFlag("port") { servePort = UInt16(v) }
if let v = takeFlag("relay") { relaySetting = v }
if let v = takeFlag("relay-host") { relayHosts = v }
if let v = takeFlag("web") { webPort = UInt16(v) }
if let v = takeFlag("web-cert") { webCert = v }
if let v = takeFlag("web-key") { webKey = v }
if takeFlag("tcp") != nil {
    die("--tcp is gone: TCP links are replaced by gctnet. Use --remote=<ticket> (`gctd ticket` there) or a [host.<name>] name")
}
let cliAuthToken: String = cliToken ?? env["GCT_TOKEN"] ?? ""

// MARK: - CLI client

// One-shot connection: greet (drains the server's eager welcome), run,
// drain the tagged reply, close. The daemon's serve() always emits a
// welcome on connect, then answers each request — so every command reads
// exactly: welcome, answer. Routes to --remote/GCT_REMOTE (a ticket with
// --token/GCT_TOKEN, or ssh), else the local unix socket.
final class GCTClient {
    let conn: Conn
    // Kept alive as long as the connection: its streams ride on it.
    private var net: NetNode?

    init?() {
        guard let target = cliRemote else {
            let fd = connectUnixSocket(sockPath)
            guard fd >= 0 else { return nil }
            conn = Conn(fd: fd)
            _ = conn.readFrame() // eager welcome
            return
        }

        let host = remoteHost(target)
        do {
            if case .ticket = host.address {
                net = try NetNode.dialer(relays: PeerConfig.loadRelays())
            }
            conn = Conn(fd: try RemoteLink.connect(host, net: net))
        } catch {
            die("\(host.address?.shown ?? target): \(error)", .unreachable)
        }
        _ = conn.send(tag: .hello, json: Hello(version: ProtoVersion))
        _ = conn.readFrame() // eager welcome
    }
    // Next reply frame. Broadcast state updates (paneMeta/groupMeta/...)
    // may arrive first on a busy daemon — skip those; the tagged replies
    // (welcome, paneCreated, paneDump, groupCreated, errorReply) pass
    // through. Never skip welcome/paneList: listPanes ANSWERS with them.
    func nextReply() -> Frame? {
        while let f = conn.readFrame() {
            switch f.tag {
            case .paneMeta, .groupMeta, .groupExit, .paneExit, .peerState:
                continue
            default:
                return f
            }
        }
        return nil
    }
    func welcome() -> Welcome? {
        _ = conn.send(tag: .listPanes, json: Hello(version: ProtoVersion))
        // Other clients' creates may broadcast first: skip to the answer.
        while let f = nextReply() {
            if f.tag == .errorReply {
                return nil
            }
            if f.tag == .welcome || f.tag == .paneList {
                return f.decode()
            }
        }
        return nil
    }
}

// --remote's target: a ticket, "ssh <dest>", or a [host.<name>] from config
// (whose token is used unless --token says otherwise).
func remoteHost(_ target: String) -> PeerHost {
    if let known = PeerConfig.load().first(where: { $0.name == target }) {
        var h = known
        if cliToken != nil || env["GCT_TOKEN"] != nil { h.token = cliAuthToken }
        return h
    }
    switch RemoteAddress.parse(target) {
    case .ticket(let t):
        return PeerHost(name: target, ticket: t, token: cliAuthToken)
    case .ssh(let dest):
        return PeerHost(name: target, ssh: dest)
    case nil:
        die("--remote: not a ticket, ssh destination or [host] name: \(target)", .usage)
    }
}

let sendUsage = "send <pane> [text]... [--no-newline] [--paste]  (no text: read stdin)"
let notifyUsage = "notify <pane> [title=..] <text>...  |  notify <pane> --hook"
let bracketedPasteStart = "\u{1B}[200~"
let bracketedPasteEnd = "\u{1B}[201~"

// What the Enter key sends. "\n" is ^J: shells don't care, but claude and
// codex read it as "new line, don't submit".
let enterKey = Data([0x0D])
// Text and Enter in one burst looks like a paste, and a pasted Enter doesn't
// submit either. So Enter waits for the program to finish reading: codex takes
// ~0.3ms per typed byte, a bracketed paste (typed: 0) is instant.
let enterBaseDelay: TimeInterval = 0.2
let enterDelayPerByte: TimeInterval = 0.001
let enterMaxDelay: TimeInterval = 5

func enterDelay(typed bytes: Int) -> TimeInterval {
    min(enterBaseDelay + Double(bytes) * enterDelayPerByte, enterMaxDelay)
}

// \xHH (any byte: \x03 is ^C, \xff is 0xFF, not UTF-8), \e, \n, \t, \r,
// \\ -> the bytes they name. Anything else keeps its backslash.
func unescapeKeys(_ s: String) -> Data {
    let chars = Array(s.unicodeScalars)
    var out = Data()
    func put(_ c: Unicode.Scalar) { out.append(contentsOf: String(c).utf8) }
    var i = 0

    while i < chars.count {
        let c = chars[i]
        guard c == "\\", i + 1 < chars.count else { put(c); i += 1; continue }

        let e = chars[i + 1]
        if e == "x", i + 3 < chars.count, let byte = hexByte(chars[i + 2], chars[i + 3]) {
            out.append(byte)
            i += 4
            continue
        }

        switch e {
        case "n": put("\n")
        case "t": put("\t")
        case "r": put("\r")
        case "e": put("\u{1B}")
        case "\\": put("\\")
        default: put(c); put(e)
        }
        i += 2
    }
    return out
}

// A created broadcast answers us only if it echoes our reqID. Old
// daemons echo nothing: take the first, as before.
func ours(_ echoed: String?, _ sent: String, _ w: Welcome) -> Bool {
    w.version < ReqIDProtoVersion || echoed == sent
}

func hexByte(_ hi: Unicode.Scalar, _ lo: Unicode.Scalar) -> UInt8? {
    UInt8(String(hi) + String(lo), radix: 16)
}

// Claude Code hook payload -> notification text. Notification hooks carry
// the message; Stop means the turn finished. Nil = nothing to say.
func hookNotice(_ raw: Data) -> (title: String, body: String)? {
    let title = "Claude Code"
    guard let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return nil }

    if let message = obj["message"] as? String, !message.isEmpty { return (title, message) }
    if obj["hook_event_name"] as? String == "Stop" { return (title, "Finished, waiting for you") }
    return nil
}

// Resolve a pane by uuid (optionally `pane:`-typed), unique uuid prefix,
// exact name, or short uuid suffix. "self" = this pane (requires
// GCT_PANE_ID in env, i.e. called from a pane). Ambiguity lists the
// candidates and exits notFound, changing nothing.
func resolvePane(_ w: Welcome, _ raw: String) -> PaneMeta? {
    // Guests (panes hosted for a peer) resolve too, so `close` can reap one.
    let all = w.panes + w.guests
    let q: String
    if raw == "self" {
        guard let id = env["GCT_PANE_ID"], !id.isEmpty else {
            bad("self needs GCT_PANE_ID (run from inside a GCT pane)")
        }
        q = id
    } else {
        q = untyped(raw, kind: PaneKind)
    }
    guard !q.isEmpty else { bad("empty pane id") }

    func uuid(_ p: PaneMeta) -> String { p.id.uuid.uuidString.lowercased() }
    let lower = q.lowercased()
    if let hit = all.first(where: { uuid($0) == lower }) { return hit }
    // Ambiguous prefix: a unique name may still settle it, else refuse.
    let prefixed = all.filter { uuid($0).hasPrefix(lower) }
    if prefixed.count == 1 { return prefixed[0] }
    func called(_ ps: [PaneMeta]) -> [PaneMeta] { ps.filter { ($0.name ?? "Terminal") == q } }
    // A guest only answers to a name no local pane has.
    let local = called(w.panes)
    let named = local.isEmpty ? called(w.guests) : local
    if named.count == 1 { return named[0] }
    if named.count > 1 { ambiguous(q, named.map(paneRow)) }
    if prefixed.count > 1 { ambiguous(q, prefixed.map(paneRow)) }

    guard q.count >= MinSuffix else { return nil }
    let tailed = all.filter { uuid($0).hasSuffix(lower) }
    if tailed.count > 1 { ambiguous(q, tailed.map(paneRow)) }
    return tailed.first
}

func resolveGroup(_ w: Welcome, _ raw: String) -> GroupMeta? {
    let q = untyped(raw, kind: GroupKind)
    guard !q.isEmpty else { bad("empty group id") }

    func uuid(_ g: GroupMeta) -> String { g.id.uuid.uuidString.lowercased() }
    let lower = q.lowercased()
    if let hit = w.groups.first(where: { uuid($0) == lower }) { return hit }
    // Same ambiguity rule as resolvePane.
    let prefixed = w.groups.filter { uuid($0).hasPrefix(lower) }
    if prefixed.count == 1 { return prefixed[0] }
    let named = w.groups.filter { ($0.name ?? "") == q }
    if named.count == 1 { return named[0] }
    if named.count > 1 { ambiguous(q, named.map(groupRow)) }
    if prefixed.count > 1 { ambiguous(q, prefixed.map(groupRow)) }

    guard q.count >= MinSuffix else { return nil }
    let tailed = w.groups.filter { uuid($0).hasSuffix(lower) }
    if tailed.count > 1 { ambiguous(q, tailed.map(groupRow)) }
    return tailed.first
}

// `key=value` args after the subcommand.
func flags(_ args: [String]) -> [String: String] {
    var out = [String: String]()
    for a in args {
        guard let eq = a.firstIndex(of: "=") else { bad("expected key=value, got \(a)") }
        out[String(a[..<eq])] = String(a[a.index(after: eq)...])
    }
    return out
}

// "x,y,w,h" in world points, e.g. "0,0,900,560".
func parseRect(_ raw: String) -> Rect {
    let n = raw.split(separator: ",").compactMap { Double($0) }
    // nan/inf parse as Double but can't be JSON-encoded: send would fail
    // silently and the CLI would wait on a reply forever.
    guard n.count == 4, n.allSatisfy(\.isFinite) else { bad("rect must be x,y,w,h, got \(raw)") }
    return Rect(x: n[0], y: n[1], w: n[2], h: n[3])
}

// Optional numeric flag; present-but-garbage dies instead of guessing.
func number(_ f: [String: String], _ key: String) -> Double? {
    guard let raw = f[key] else { return nil }
    guard let n = Double(raw), n.isFinite else { bad("\(key) must be a number, got \(raw)") }
    return n
}

// Where a HUD docks: a corner, the insets from it, and its size, all in
// screen points. dx=/dy= default to a small gap off the window edge.
func hudPlacement(corner raw: String, _ f: [String: String], size: Extent) -> HudPlacement {
    guard let corner = HudCorner(name: raw) else {
        bad("corner must be top-left, top-right, bottom-left or bottom-right, got \(raw)")
    }

    return HudPlacement(corner: corner,
                        dx: number(f, "dx") ?? HudPlacement.defaultInset,
                        dy: number(f, "dy") ?? HudPlacement.defaultInset,
                        w: size.w, h: size.h)
}

// open's size, from exactly one of job= (cells by what it's for), cells=
// (cols,rows) or size= (points, or w%,h% of the caller). rect= sizes
// itself. None is an error: no default fits every job.
//   job=agent      100x50 cells
//   cells=40,80    40 cols, 80 rows
//   size=33%,100%  a third of the caller, full height
func openExtent(_ f: [String: String], cells: CellMetrics, caller: Rect?) -> Extent {
    let given = ["job", "cells", "size", "rect"].filter { f[$0] != nil }
    let jobs = Job.allCases.map(\.rawValue).joined(separator: "|")
    guard !given.isEmpty else {
        bad("open needs a size: job=\(jobs), cells=cols,rows, size=w,h (points) or w%,h% (of the caller)")
    }
    guard given.count == 1 else {
        bad("pick one of \(given.map { "\($0)=" }.joined(separator: ", "))")
    }

    if let raw = f["job"] {
        guard let job = Job(rawValue: raw) else { bad("job must be \(jobs), got \(raw)") }
        return cells.frame(cols: job.cells.cols, rows: job.cells.rows)
    }
    if let raw = f["cells"] {
        guard let g = try? Grid.cells(raw) else { bad("cells must be cols,rows, got \(raw)") }
        return cells.frame(cols: g.cols, rows: g.rows)
    }
    guard let raw = f["size"] else { return Extent(w: 0, h: 0) }

    do {
        return try Placement.size(raw, caller: caller)
    } catch SizeError.needsCaller {
        bad("size=\(raw) is a share of the calling pane; there is none (use w,h)")
    } catch {
        bad("size must be w,h or w%,h%, got \(raw)")
    }
}

// What a refusal suggests instead: open takes cells, move and hud points.
enum FloorHint: String {
    case cells = "use job= or cells=cols,rows"
    case points = "sizes are points"
}

// Refuses a pane under the cell floor, saying what it would have been:
// size=120,30 reads as points, not cols,rows.
func needFloor(_ e: Extent, cells: CellMetrics, hint: FloorHint) {
    guard !cells.fits(e) else { return }

    let g = cells.grid(of: e)
    let f = cells.floor
    bad("\(Int(e.w))x\(Int(e.h))pt is \(g.cols)x\(g.rows) cells; the smallest pane is "
        + "\(CellMetrics.minCols)x\(CellMetrics.minRows) (\(Int(f.w.rounded(.up)))x\(Int(f.h.rounded(.up)))pt); "
        + hint.rawValue)
}

// `for=10m`: how long wait gives up after. Absent = forever.
func waitLimit(_ f: [String: String]) -> TimeInterval? {
    guard let raw = f["for"] else { return nil }
    guard let secs = Span.parse(raw), secs > 0 else { bad("for= takes a span like 90s, 10m, 2h, got \(raw)") }
    return secs
}

// Relay a scripted canvas command; like focus, the broadcast IS the
// delivery, so only an errorReply (bad pane) is surfaced.
func sendCanvas(_ c: GCTClient, _ cmd: CanvasCommand) -> Never {
    _ = c.conn.send(tag: .canvasCommand, json: cmd)
    if let r = c.nextReply(), r.tag == .errorReply,
       let e: ErrorReply = r.decode() { die(e.message) }
    exit(0)
}

// MARK: - ANSI scrubber (for `dump --strip-ansi`)

func stripANSI(_ s: String) -> String {
    var out = ""
    out.reserveCapacity(s.count)
    var j = s.startIndex
    let end = s.endIndex
    while j < end {
        let c = s[j]
        if c == "\u{1B}" {
            let k = s.index(after: j)
            if k < end && s[k] == "[" {
                // CSI: consume through the final byte (@-~).
                var m = s.index(after: k)
                while m < end {
                    let d = s[m]
                    if d >= "@" && d <= "~" {
                        j = s.index(after: m)
                        break
                    }
                    m = s.index(after: m)
                }
                if m >= end { j = end }
                continue
            }
            if k < end && (s[k] == "]" || s[k] == "P" || s[k] == "X" || s[k] == "^" || s[k] == "_") {
                // OSC/APC/DCS/...: consume through ESC \ or BEL.
                var m = s.index(after: k)
                while m < end {
                    if s[m] == "\u{07}" { m = s.index(after: m); break }
                    if s[m] == "\u{1B}" {
                        let n = s.index(after: m)
                        if n < end && s[n] == "\\" { m = s.index(after: n); break }
                    }
                    m = s.index(after: m)
                }
                j = m
                continue
            }
            // Lone ESC + one char (charset selects etc.): drop both.
            j = k < end ? s.index(after: k) : end
            continue
        }
        if c == "\u{07}" || c == "\u{08}" { j = s.index(after: j); continue } // BEL/BS
        out.append(c)
        j = s.index(after: j)
    }
    return out
}

// A flag beats the saved file; neither means open.
func launchToken(_ store: TokenStore) -> (String, TokenSource) {
    let weakTokenChars = 16
    if cliToken != nil || env["GCT_TOKEN"] != nil {
        if !cliAuthToken.isEmpty, cliAuthToken.count < weakTokenChars {
            log("token is short: `gctd token rotate` makes a strong one")
        }
        return (cliAuthToken, cliAuthToken.isEmpty ? .none : .flag)
    }
    if let saved = store.load() {
        return (saved, .file)
    }
    return ("", .none)
}

// --port puts the daemon on the network; without it the node only dials the
// [host.*] peers. A node that can't start leaves the daemon local-only.
func startNet(dir: String) -> (NetNode?, NetNode.Role) {
    let relays = PeerConfig.loadRelays()
    guard let port = servePort else {
        do {
            return (try NetNode(dir: dir, role: .client, relays: relays), .client)
        } catch {
            log("network: \(error)")
            return (nil, .client)
        }
    }

    var relayPort = defaultRelayPort
    if let setting = relaySetting {
        relayPort = setting == relayOff ? 0 : UInt16(setting) ?? defaultRelayPort
    }
    let hosts = relayHosts.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    do {
        let net = try NetNode(dir: dir, role: .serve, port: port, relayPort: relayPort,
                              relayHosts: hosts, relays: relays)
        return (net, .serve)
    } catch {
        log("network on udp \(port): \(error); local socket only")
        return (nil, .serve)
    }
}

// --web: the browser door. Its sessions reach the server like any network
// peer's; no token, no way in. Flags and env beat `[web]` in config.toml,
// which is how the daemon the app launches gets one:
//
//   [web]
//   port = 7443
//   cert = "/path/fullchain.pem"   # optional, with key; else self-signed
//   key = "/path/privkey.pem"
func startWeb(_ net: NetNode?) {
    let saved = PeerConfig.table("web")
    if webPort == nil {
        webPort = saved["port"].flatMap { UInt16($0) }
    }
    if webCert.isEmpty, webKey.isEmpty {
        webCert = saved["cert"] ?? ""
        webKey = saved["key"] ?? ""
    }
    guard let port = webPort, port > 0 else { return }
    guard let net else {
        log("web on tcp \(port): no network node; door closed")
        return
    }

    do {
        let fingerprint = try net.openWeb(port: port, cert: webCert, key: webKey)
        log("web on https://<this machine>:\(port) (cert sha256 \(fingerprint))")
    } catch {
        log("web on tcp \(port): \(error)")
    }
}

func usage() -> Never {
    fputs(helpText(nil) ?? "", stderr)
    exit(CLIExit.usage.rawValue)
}

guard let verb = args.first else {
    // No subcommand: serve the daemon (single instance via pid file).
    // flock, not kill(pid, 0): the kernel drops the lock when we die, so a
    // stale file whose pid got recycled can't block startup.
    guard let pidLock = PidLock(path: pidPath) else {
        log("another daemon already running")
        exit(0)
    }
    pidLock.write(ProcessInfo.processInfo.processIdentifier)

    // One-time migration from the pre-rename support dir, so an existing pane
    // layout survives the move to Application Support/Grand Central Terminal.
    let fm = FileManager.default
    let legacyDir = (NSHomeDirectory() as NSString)
        .appendingPathComponent("Library/Application Support/tmuxInfiniteCanvas")
    // Isolated instances (GCT_STATE set) never inherit the legacy layout.
    if env["GCT_STATE"] == nil, !fm.fileExists(atPath: statePath),
       fm.fileExists(atPath: legacyDir + "/state.json") {
        try? fm.createDirectory(atPath: supportDir, withIntermediateDirectories: true)
        try? fm.copyItem(atPath: legacyDir + "/state.json", toPath: statePath)
        log("migrated pane state from \(legacyDir)")
    }

    let state = StateStore(path: statePath)
    // Next to state.json, so isolated instances (GCT_STATE) get their own.
    let stateDir = (statePath as NSString).deletingLastPathComponent
    let idPath = stateDir + "/daemon.id"
    let tokenStore = TokenStore(path: stateDir + "/token")
    let (token, source) = launchToken(tokenStore)
    let (net, role) = startNet(dir: stateDir + "/net")
    startWeb(net)
    let server = Server(state: state, sockPath: sockPath, net: net, netRole: role,
                        token: token, tokenSource: source, tokenStore: tokenStore,
                        daemonID: DaemonID.load(path: idPath))

    signal(SIGPIPE, SIG_IGN)
    // On TERM/INT: save pending state, exit. Children get EIO on their pty
    // master once we die and exit. A dispatch source, not a C handler:
    // that can't capture the store.
    let stopSignals = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        src.setEventHandler {
            state.saveNow()
            exit(0)
        }
        src.resume()
        return src
    }

    withExtendedLifetime(stopSignals) {
        server.run()
    }
    fatalError("unreachable")
}

let rest = Array(args.dropFirst())
// Where along the cable `gctd tie` puts a tie unless told (0...1).
let defaultTieAt = 0.4

func needClient() -> GCTClient {
    guard let c = GCTClient() else { die("daemon not running (\(sockPath))", .unreachable) }
    return c
}

// `gctd <cmd> --help`: first arg only, so `send <pane> --help` stays keystrokes.
if rest.first == "--help" { printHelp(verb) }

switch verb {
case "version", "--version":
    print("gctd \(GCTVersion) (proto \(ProtoVersion))")
    exit(0)

case "status", "list":
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    if rest.contains("--json") {
        printJSON(listJSON(w))
        exit(0)
    }
    if w.panes.isEmpty { print("no panes") }
    let auto = AutoName.names(w.panes.map {
        AutoName.Pane(id: $0.id, cwd: $0.cwd, proc: $0.proc, title: $0.title,
                      repoRoot: $0.repoRoot, worktree: $0.worktree)
    }, home: daemonHome())
    for p in w.panes {
        let name = p.name ?? auto[p.id] ?? "Terminal"
        let host = p.host == LocalHost ? "" : "  host=\(p.host)\(p.offline ? " (offline)" : "")"
        print("\(p.id)  \(name)  \(p.cwd)  exited=\(p.exited)\(host)")
    }
    for g in w.guests {
        print("guest \(g.id)  \(g.name ?? "Terminal")  \(g.cwd)  guest-of=\(g.guestOf ?? "?")")
    }
    for peer in w.peers {
        print("peer \(peer.name)  \(peer.up ? "up" : "down")")
    }
    for g in w.groups {
        print("group \(g.id)  \(g.name ?? "")  members=\(g.members.count)")
    }
    let names = Dictionary(uniqueKeysWithValues: w.panes.map { ($0.id, $0.name ?? auto[$0.id] ?? "Terminal") })
    for t in w.ties {
        let cables = t.strands.map { "\(names[$0.parent] ?? "?")>\(names[$0.child] ?? "?")" }
        print("tie \(t.id)  at=\(String(format: "%.2f", t.s))  \(cables.joined(separator: " "))")
    }
    exit(0)

case "stop":
    let c = needClient()
    _ = c.conn.send(tag: .killDaemon, json: Hello(version: ProtoVersion))
    exit(0)

case "open":
    // Placement: daemon resolves against live layout (overlap-free stream),
    // so ask for origin-adjacent and let arbitration land it. Prefer beside
    // the calling pane (self) when resolvable, else canvas origin.
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    let waiting = rest.contains("--wait")
    if waiting, w.version < WaitProtoVersion { die(staleDaemon) }
    let keepOpen = rest.contains("--keep-open")
    if keepOpen, w.version < KeepOpenProtoVersion { die(staleKeepOpen) }
    let f = flags(rest.filter { $0 != "--wait" && $0 != "--keep-open" })
    if keepOpen, f["host"] != nil { bad("--keep-open runs the pane here; drop host=") }
    let limit = waitLimit(f)
    if limit != nil, !waiting { bad("for= needs --wait") }
    var anchor = Rect(x: 0, y: 0, w: 900, h: 560)
    var join: GroupID?
    var callerLink: PaneID?
    var caller = env["GCT_PANE_ID"].flatMap { selfID in
        w.panes.first(where: { $0.id.uuid.uuidString == selfID })
    }
    // parent= stands in for the caller: placed beside it, wired to it.
    var parent: PaneID?
    if let pq = f["parent"] {
        guard let p = resolvePane(w, pq) else { missing("pane \(pq)") }
        caller = p
        parent = p.id
    }
    if let me = caller {
        join = w.groups.first(where: { $0.members.contains(me.id) })?.id
        callerLink = me.id
    }
    // Explicit group= name/id joins that group instead (daemon admits).
    if let gq = f["group"], let g = resolveGroup(w, gq) {
        join = g.id
        callerLink = nil
    }
    // side= picks the caller's edge (right by default); size=w,h or w%,h%
    // (of the caller) resizes to fit the job. Both need a caller to anchor.
    var side: Side?
    if let raw = f["side"] {
        guard let parsed = Side(rawValue: raw) else {
            bad("side must be right, left, above or below, got \(raw)")
        }
        side = parsed
    }
    if side != nil, caller == nil { bad("side= needs a calling pane or parent=") }
    if side != nil, f["rect"] != nil { bad("side= and rect= both place the pane; pick one") }
    // hud= docks it to the screen instead of the layout: no side, no rect,
    // and a size in screen points (a share of some pane means nothing there).
    if let corner = f["hud"] {
        if w.version < HudProtoVersion { die(staleHud) }
        if side != nil || f["rect"] != nil { bad("hud= docks to the screen; drop side= and rect=") }
        if f["size"]?.contains("%") == true { bad("hud=\(corner) takes job=, cells= or size=w,h in screen points") }
    }
    // No default size, caller or not: say one fit for the job.
    let cells = w.cells ?? .fallback
    var extent = openExtent(f, cells: cells, caller: caller?.rect)
    if let me = caller { anchor = Placement.beside(me.rect, side: side ?? .right, size: extent) }
    // Explicit rect=x,y,w,h (world points) pins the spot; still resolved.
    if let r = f["rect"] {
        anchor = parseRect(r)
        extent = Extent(w: anchor.w, h: anchor.h)
    } else if caller == nil {
        anchor.w = extent.w
        anchor.h = extent.h
    }
    needFloor(extent, cells: cells, hint: .cells)
    // No cwd= opens where the caller stands (agents expect `cd repo; gctd
    // open cmd=make` to build the repo, not $HOME).
    // host= opens on a peer, where this machine's cwd means nothing.
    let peerHost = f["host"]
    if peerHost != nil, w.version < PeerProtoVersion { die(stalePeers) }
    let cwd = f["cwd"] ?? (peerHost == nil ? FileManager.default.currentDirectoryPath : nil)
    // worktree=<branch>: the daemon finds or makes it from the repo cwd is in.
    if f["worktree"] != nil, w.version < WorktreeProtoVersion { die(staleWorktree) }
    if f["worktree"] != nil, cwd == nil { bad("worktree= on host= needs cwd= in a repo on that host") }
    let reqID = UUID().uuidString
    let hud = f["hud"].map { hudPlacement(corner: $0, f, size: extent) }
    if hud != nil { join = nil }
    _ = c.conn.send(tag: .createPane, json: CreatePane(
        rect: anchor, cwd: cwd, name: f["name"], command: f["cmd"],
        joinGroup: join, joinDirection: join == nil ? nil : (side ?? .right).rawValue,
        keepOpen: keepOpen,
        parent: parent ?? (f["rect"] == nil ? callerLink : nil), reqID: reqID,
        host: peerHost, hud: hud, worktree: f["worktree"]))
    // Answer is a paneCreated broadcast; errorReply on spawn failure.
    // Tag-check first: a stray broadcast decodes as nothing, not as the
    // wrong reply (all reply shapes are [$id] flat strings otherwise).
    // reqID: another client's concurrent create is not our answer.
    while let r = c.nextReply() {
        if r.tag == .paneCreated, let m: PaneCreated = r.decode(), ours(m.reqID, reqID, w) {
            print(m.meta.id)
            if waiting { awaitExit(c, m.meta.id, limit: limit) }
            exit(0)
        }
        if r.tag == .errorReply, let e: ErrorReply = r.decode() { die(e.message) }
    }
    die("no reply from daemon")

case "dump":
    guard !rest.isEmpty else { bad("dump <pane> [limit=N] [--strip-ansi]") }
    var strip = false
    var limit = 0
    var target: String?
    for a in rest {
        if a == "--strip-ansi" || a == "--strip" { strip = true }
        else if a.hasPrefix("limit=") { guard let n = Int(a.dropFirst(6)) else { bad("bad limit") }; limit = n }
        else if target == nil { target = a }
        else { bad("unexpected \(a)") }
    }
    guard let tq = target else { bad("dump <pane> [limit=N] [--strip-ansi]") }
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard let pane = resolvePane(w, tq) else { missing("pane \(tq)") }
    _ = c.conn.send(tag: .dumpPane, json: DumpPane(id: pane.id, limit: limit))
    while let r = c.nextReply() {
        if r.tag == .paneDump, let d: PaneDump = r.decode() {
            var text: String
            if d.base64, let raw = Data(base64Encoded: d.data) {
                text = String(data: raw, encoding: .utf8) ?? "<binary>"
            } else {
                text = d.data
            }
            if strip { text = stripANSI(text) }
            fputs(text, stdout)
            if !text.hasSuffix("\n") { fputs("\n", stdout) }
            if d.truncated {
                fputs("[truncated: showing last \(d.bytes) bytes, ring dropped \(d.dropped)]\n", stderr)
            }
            exit(0)
        }
        if r.tag == .errorReply, let e: ErrorReply = r.decode() { die(e.message) }
    }
    die("no reply from daemon")

case "send":
    // send <pane> [text]... — keys, not a shell command: the bytes land
    // in the pane's stdin exactly as typed (+ Enter by default).
    // No text args reads stdin, so output pipes between panes:
    //   gctd dump build --strip-ansi | gctd send agent --paste
    guard rest.count >= 1 else { bad(sendUsage) }
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard let pane = resolvePane(w, rest[0]) else { missing("pane \(rest[0])") }
    var parts = Array(rest.dropFirst())
    var newline = true
    var paste = false
    parts.removeAll {
        if $0 == "--no-newline" { newline = false; return true }
        if $0 == "--paste" { paste = true; return true }
        return false
    }

    // Bytes, not String: \xHH may name bytes that aren't valid UTF-8.
    let lf = UInt8(ascii: "\n")
    var keys: Data
    if parts.isEmpty {
        guard isatty(STDIN_FILENO) == 0 else { bad(sendUsage) }
        keys = FileHandle.standardInput.readDataToEndOfFile()
        // The piped payload is literal; its last newline is just EOF.
        if keys.last == lf { keys.removeLast() }
    } else {
        keys = unescapeKeys(parts.joined(separator: " "))
    }
    guard !keys.isEmpty else { bad(sendUsage) }

    // Bracketed paste: a multi-line payload lands as one paste instead of
    // running line by line. The app must have asked for it (DECSET 2004).
    if paste { keys = Data(bracketedPasteStart.utf8) + keys + Data(bracketedPasteEnd.utf8) }
    _ = c.conn.sendData(tag: .inputPane, paneID: pane.id, data: keys)
    if newline {
        Thread.sleep(forTimeInterval: enterDelay(typed: paste ? 0 : keys.count))
        _ = c.conn.sendData(tag: .inputPane, paneID: pane.id, data: enterKey)
    }
    exit(0)

case "notify":
    // notify <pane> [title=..] <text>... | --hook
    // Desktop notification that focuses the pane when clicked. --hook
    // reads a Claude Code hook payload on stdin and never fails: a hook
    // must not block the agent.
    let isHook = rest.contains("--hook")
    let words = rest.filter { $0 != "--hook" }
    guard let target = words.first else { bad(notifyUsage) }

    var title: String?
    var body = words.dropFirst().filter { !$0.hasPrefix("title=") }.joined(separator: " ")
    if let t = words.first(where: { $0.hasPrefix("title=") }) { title = String(t.dropFirst("title=".count)) }

    if isHook {
        if target == "self", env["GCT_PANE_ID"] == nil { exit(0) }
        let hook = hookNotice(FileHandle.standardInput.readDataToEndOfFile())
        guard let hook else { exit(0) }
        title = title ?? hook.title
        body = hook.body
    }
    guard !body.isEmpty else { bad(notifyUsage) }

    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard let pane = resolvePane(w, target) else { missing("pane \(target)") }
    _ = c.conn.send(tag: .notifyPane, json: PaneNotify(id: pane.id, title: title, body: body))
    exit(0)

case "close":
    guard rest.count == 1 else { bad("close <pane>") }
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard let pane = resolvePane(w, rest[0]) else { missing("pane \(rest[0])") }
    _ = c.conn.send(tag: .closePane, json: PaneRef(id: pane.id))
    exit(0)

case "tie":
    let args = rest.filter { !$0.contains("=") }
    guard args.count >= 3 else { bad("tie <parent> <child> <child>... [at=0.4]") }
    let f = flags(rest.filter { $0.contains("=") })
    let at = f["at"].flatMap(Double.init) ?? defaultTieAt
    guard (0...1).contains(at) else { bad("at must be 0...1, got \(f["at"] ?? "")") }

    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard let parent = resolvePane(w, args[0]) else { missing("pane \(args[0])") }
    let strands = args.dropFirst().map { q -> TieMeta.Strand in
        guard let child = resolvePane(w, q) else { missing("pane \(q)") }
        guard child.parent == parent.id else { die("\(q) was not spawned by \(args[0]): no cable to tie") }
        return TieMeta.Strand(parent: parent.id, child: child.id)
    }

    let tie = TieMeta(s: at, strands: strands)
    _ = c.conn.send(tag: .setTie, json: tie)
    while let r = c.nextReply() {
        if r.tag == .tieMeta, let m: TieMeta = r.decode(), m.id == tie.id { print(m.id); exit(0) }
        if r.tag == .errorReply, let e: ErrorReply = r.decode() { die(e.message) }
    }
    die("no reply from daemon")

case "untie":
    guard rest.count == 1 else { bad("untie <tie>") }
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    let matches = w.ties.filter { $0.id.hasPrefix(rest[0].uppercased()) || $0.id == rest[0] }
    guard matches.count == 1 else { die(matches.isEmpty ? "no such tie \(rest[0])" : "ambiguous tie \(rest[0])", .notFound) }
    _ = c.conn.send(tag: .removeTie, json: TieRef(id: matches[0].id))
    exit(0)

case "rename":
    guard rest.count == 2, rest[1].hasPrefix("name=") else { bad("rename <pane> name=..") }
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard let pane = resolvePane(w, rest[0]) else { missing("pane \(rest[0])") }
    let name = String(rest[1].dropFirst(5))
    _ = c.conn.send(tag: .renamePane, json: RenamePane(id: pane.id, name: name.isEmpty ? nil : name))
    exit(0)

case "group":
    guard rest.count >= 2 else { bad("group <pane>... name=.. [color=#..]") }
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    var name: String?
    var color: String?
    var panes = [PaneID]()
    for a in rest {
        if a.hasPrefix("name=") { name = String(a.dropFirst(5)) }
        else if a.hasPrefix("color=") { color = String(a.dropFirst(6)) }
        else if let p = resolvePane(w, a) { panes.append(p.id) }
        else { missing("pane \(a)") }
    }
    guard panes.count >= 2 else { bad("group needs 2+ panes") }
    let reqID = UUID().uuidString
    _ = c.conn.send(tag: .createGroup, json: CreateGroup(name: name, color: color, members: panes, reqID: reqID))
    while let r = c.nextReply() {
        if r.tag == .groupCreated, let m: GroupCreated = r.decode(), ours(m.reqID, reqID, w) { print(m.meta.id); exit(0) }
        if r.tag == .errorReply, let e: ErrorReply = r.decode() { die(e.message) }
    }
    die("no reply from daemon")

case "ungroup":
    guard rest.count == 1 else { bad("ungroup <group>") }
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard let g = resolveGroup(w, rest[0]) else { missing("group \(rest[0])") }
    _ = c.conn.send(tag: .deleteGroup, json: GroupRef(id: g.id))
    exit(0)

case "focus":
    guard rest.count == 1 else { bad("focus <pane>") }
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard let pane = resolvePane(w, rest[0]) else { missing("pane \(rest[0])") }
    // Daemon validates + broadcasts paneFocus; the canvas focuses,
    // raises, and centers per its camera-follows/fits flags. No success
    // reply — the broadcast IS the delivery (canvas may be hidden).
    // Drain one frame so a bad id surfaces errorReply instead of
    // silently succeeding.
    _ = c.conn.send(tag: .focusPane, json: PaneRef(id: pane.id))
    if let r = c.nextReply(), r.tag == .errorReply,
       let e: ErrorReply = r.decode() { die(e.message) }
    exit(0)

case "move":
    // gctd move <pane> rect=x,y,w,h: place a pane (daemon-resolved, so
    // the no-overlap policy still holds). Scene staging for demos.
    guard (2...3).contains(rest.count), rest[1].hasPrefix("rect=") else { bad(moveUsage) }
    let manual: Bool?
    switch rest.dropFirst(2).first {
    case nil: manual = nil
    case "manual=true": manual = true
    case "manual=false": manual = false
    default: bad(moveUsage)
    }
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard let pane = resolvePane(w, rest[0]) else { missing("pane \(rest[0])") }
    let rect = parseRect(String(rest[1].dropFirst("rect=".count)))
    needFloor(Extent(w: rect.w, h: rect.h), cells: w.cells ?? .fallback, hint: .points)
    _ = c.conn.send(tag: .movePane, json: MovePane(id: pane.id, rect: rect, manualPlacement: manual))
    exit(0)

case "hud":
    // gctd hud <pane> on|off [corner=top-left] [size=w,h] [dx=..] [dy=..]
    // on docks the pane to the screen: it holds its spot while the camera
    // pans and zooms, and stays up across sessions. off lets it go back to
    // the canvas, where it was before it was docked.
    guard rest.count >= 2, rest[1] == "on" || rest[1] == "off" else { bad(hudUsage) }
    let f = flags(Array(rest.dropFirst(2)))
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard w.version >= HudProtoVersion else { die(staleHud) }
    guard let pane = resolvePane(w, rest[0]) else { missing("pane \(rest[0])") }
    guard rest[1] == "on" else {
        _ = c.conn.send(tag: .setHud, json: SetHud(id: pane.id, hud: nil, rect: pane.rect))
        exit(0)
    }

    var extent = Extent(w: pane.rect.w, h: pane.rect.h)
    if let s = f["size"] {
        do {
            extent = try Placement.size(s, caller: nil)
        } catch {
            bad("size must be w,h in screen points, got \(s)")
        }
        needFloor(extent, cells: w.cells ?? .fallback, hint: .points)
    }
    let place = hudPlacement(corner: f["corner"] ?? "top-left", f, size: extent)
    _ = c.conn.send(tag: .setHud, json: SetHud(id: pane.id, hud: place, rect: pane.rect))
    exit(0)

case "camera":
    // gctd camera [pane] [x=.. y=..] [zoom=..] [dur=..]
    // e.g. `gctd camera build zoom=0.4 dur=3` glides to build's center.
    let positional = rest.filter { !$0.contains("=") }
    guard positional.count <= 1 else { bad("camera [pane] [x=..] [y=..] [zoom=..] [dur=..]") }
    let f = flags(rest.filter { $0.contains("=") })
    let c = needClient()
    var cmd = CanvasCommand(verb: .camera,
                            x: number(f, "x"), y: number(f, "y"),
                            zoom: number(f, "zoom"), duration: number(f, "dur"))
    if let raw = positional.first {
        guard let w = c.welcome() else { die("no reply from daemon") }
        guard let pane = resolvePane(w, raw) else { missing("pane \(raw)") }
        cmd.pane = pane.id
    }
    sendCanvas(c, cmd)

case "do":
    // gctd do <action> [pane] [dur=..]: run a keybind action (config name, e.g.
    // fit-all, zoom-pane, open-new-window-right), focusing pane first.
    // dur= paces the action's camera move, e.g. `do fit-all dur=4`.
    let positional = rest.filter { !$0.contains("=") }
    guard (1...2).contains(positional.count) else { bad("do <action> [pane] [dur=..]") }
    let f = flags(rest.filter { $0.contains("=") })
    let c = needClient()
    var cmd = CanvasCommand(verb: .action, action: positional[0],
                            duration: number(f, "dur"))
    if positional.count == 2 {
        guard let w = c.welcome() else { die("no reply from daemon") }
        guard let pane = resolvePane(w, positional[1]) else { missing("pane \(positional[1])") }
        cmd.pane = pane.id
    }
    sendCanvas(c, cmd)

case "font":
    // gctd font <+N|-N|reset> [pane]: terminal text size on every pane,
    // or just one. Points, like the font-size config; lasts until relaunch.
    let positional = rest.filter { !$0.contains("=") }
    guard (1...2).contains(positional.count) else { bad("font <+N|-N|reset> [pane]") }
    var delta: Double?
    if positional[0] != "reset" {
        guard let n = Double(positional[0]), n.isFinite, n != 0 else {
            bad("font takes +N, -N or reset, got \(positional[0])")
        }
        delta = n
    }
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard w.version >= CanvasVerbProtoVersion else { die(staleVerbs) }
    var cmd = CanvasCommand(verb: .font, fontDelta: delta)
    if positional.count == 2 {
        guard let pane = resolvePane(w, positional[1]) else { missing("pane \(positional[1])") }
        cmd.pane = pane.id
    }
    sendCanvas(c, cmd)

case "session":
    // gctd session <name>: show that machine's canvas ("local" or a
    // [host.<name>]), like the Session menu. Every canvas follows.
    guard rest.count == 1 else { bad("session <name>") }
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard w.version >= CanvasVerbProtoVersion else { die(staleVerbs) }
    guard rest[0] == LocalHost || w.peers.contains(where: { $0.name == rest[0] }) else {
        missing("session \(rest[0]) (have: \(([LocalHost] + w.peers.map(\.name)).joined(separator: ", ")))")
    }
    sendCanvas(c, CanvasCommand(verb: .session, session: rest[0]))

case "inspect":
    // inspect [<pane>] [--json]: one pane in full (default: the caller).
    let words = rest.filter { $0 != "--json" }
    guard words.count <= 1 else { bad("inspect [<pane>] [--json]") }
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    let query = words.first ?? "self"
    guard let pane = resolvePane(w, query) else { missing("pane \(query)") }
    let info = paneJSON(w, pane, names: displayNames(w))
    if rest.contains("--json") {
        printJSON(info)
        exit(0)
    }
    for line in inspectLines(info) { print(line) }
    exit(0)

case "hosts":
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    let peers = peersJSON(w)
    if rest.contains("--json") {
        printJSON(["hosts": peers])
        exit(0)
    }
    if peers.isEmpty { print("no hosts") }
    for p in peers { print("\(p.name)  \(p.up ? "up" : "down")  panes=\(p.panes)") }
    exit(0)

case "wait":
    // wait <pane> [for=<span>]: leave with the pane program's exit status.
    let positional = rest.filter { !$0.contains("=") }
    guard positional.count == 1 else { bad("wait <pane> [for=10m]") }
    let limit = waitLimit(flags(rest.filter { $0.contains("=") }))
    let c = needClient()
    guard let w = c.welcome() else { die("no reply from daemon") }
    guard w.version >= WaitProtoVersion else { die(staleDaemon) }
    // Not in the layout any more? A full uuid may still be in the daemon's
    // recent-exit table; anything else is simply gone.
    let known = resolvePane(w, positional[0])?.id ?? PaneID(string: untyped(positional[0], kind: PaneKind))
    guard let id = known else { missing("pane \(positional[0])") }
    _ = c.conn.send(tag: .waitPane, json: PaneRef(id: id))
    awaitExit(c, id, limit: limit)

case "lua":
    runLua(rest)

case "bridge":
    runBridge()

case "tunnel":
    runTunnel(rest)

case "browse":
    runBrowse(rest)

case "stats":
    runStats(rest)

case "quota":
    runQuota(rest)

case "ticket":
    // ticket [--relays]: what another machine needs to link here.
    let info = netInfo(NetQuery(action: .show))
    guard let ticket = info.ticket else { die("not on the network: start gctd with --port", .failed) }
    print(rest.contains("--relays") ? info.relays.joined(separator: "\n") : ticket)
    exit(0)

case "token":
    // token | token set <t> | token rotate
    let query: NetQuery
    switch rest.first {
    case nil: query = NetQuery(action: .show)
    case "rotate": query = NetQuery(action: .rotate)
    case "set":
        guard rest.count == 2 else { bad("token set <token>") }
        query = NetQuery(action: .set, token: rest[1])
    default: bad("token [set <token> | rotate]")
    }
    let info = netInfo(query)
    print(info.token.isEmpty ? "(none: anyone with the ticket gets in)" : info.token)
    if query.action != .show, info.source == .flag {
        log("note: this daemon was launched with --token/GCT_TOKEN, which wins again at its next launch")
    }
    exit(0)

case "help", "--help", "-h":
    printHelp(rest.first)

default:
    if verb == "agent" { runAgent(rest) }
    if verb == "plugin" { runPlugin(rest) }
    usage()
}
