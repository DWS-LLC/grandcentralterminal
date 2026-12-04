// "Connect to Session": attach a daemon that isn't in config.toml.
//
//   Session menu ┐
//   ⌘P last row  ┼─► ConnectSheet ─► token ─► dial ─► shown as a session
//   ⌘⇧P action   ┘   ▲              (ticket)              │
//   BeaconListener ──┘ daemons on the LAN                 └─► offer to save
//                      (their tickets)                         (config.toml)
//
// Until saved, the host lives in GCTConfig.sessionOnly: it reconnects like any
// session, but quitting forgets it. A host already known (config or this run)
// skips the token and just opens. An ssh address has no token to ask for.

import AppKit
import Common

private let recentsKey = "connectRecents"
private let recentsLimit = 10
private let silencedKey = "connectSaveSilenced"
private let silencedHostsKey = "connectSaveSilencedHosts"
private let dialingTitle = "Connecting to"
private let offerDelaySecs: TimeInterval = 0.6
private let fallbackName = "session"

// Addresses connected to before, newest first: the sheet's drop-down.
private enum Recents {
    static func load() -> [String] {
        UserDefaults.standard.stringArray(forKey: recentsKey) ?? []
    }

    static func remember(_ address: String) {
        var all = load().filter { $0 != address }
        all.insert(address, at: 0)
        UserDefaults.standard.set(Array(all.prefix(recentsLimit)), forKey: recentsKey)
    }
}

// Whether to offer saving a host: not after "Don't ask again", not for a
// host you said never to. Kept in defaults, not config: it's about you, not the machine.
private enum SavePrefs {
    static func key(_ h: GCTRemoteHost) -> String {
        h.address?.key ?? h.name
    }

    static func asks(for key: String) -> Bool {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: silencedKey) else { return false }

        return !(defaults.stringArray(forKey: silencedHostsKey) ?? []).contains(key)
    }

    static func silenceAll() {
        UserDefaults.standard.set(true, forKey: silencedKey)
    }

    static func silence(_ key: String) {
        let defaults = UserDefaults.standard
        let hosts = defaults.stringArray(forKey: silencedHostsKey) ?? []
        defaults.set(hosts + [key], forKey: silencedHostsKey)
    }
}

extension CanvasView {
    func connectToSession() {
        guard let window, window.attachedSheet == nil else { return }

        // Listens only while the sheet is up.
        let beacons = BeaconListener()
        let sheet = ConnectSheet(saved: savedChoices(), recents: Recents.load())
        beacons.onChange = { [weak self, weak sheet] hosts in
            DispatchQueue.main.async {
                guard let self else { return }

                sheet?.update(found: self.foundChoices(hosts))
            }
        }
        beacons.start()

        sheet.present(on: window) { [weak self] target in
            beacons.stop()
            guard let target else { return }

            // The sheet must be gone before the next one comes up.
            DispatchQueue.main.async { self?.connect(to: target) }
        }
    }

    // MARK: Choices

    private func savedChoices() -> [SessionChoice] {
        GCTConfig.knownRemotes.compactMap { h in
            guard let address = h.address else { return nil }

            return SessionChoice(name: h.name, address: address, origin: address.shown,
                                 source: canvases[h.name] != nil ? .attached : .saved)
        }
    }

    // Heard on the network and not already in the list above.
    private func foundChoices(_ hosts: [DiscoveredHost]) -> [SessionChoice] {
        hosts.map { (host: $0, address: RemoteAddress.ticket($0.ticket)) }
            .filter { knownRemote($0.address) == nil }
            .map { SessionChoice(name: $0.host.name, address: $0.address, origin: $0.host.address, source: .found) }
    }

    // Same daemon, whatever its ticket's addresses say today.
    private func knownRemote(_ address: RemoteAddress) -> GCTRemoteHost? {
        GCTConfig.knownRemotes.first { $0.address?.key == address.key }
    }

    // What to call a session nothing named: "me@box" and "-J bastion box"
    // are both "box"; a ticket says nothing readable.
    private func defaultName(for address: RemoteAddress) -> String {
        guard case .ssh(let dest) = address,
              let last = dest.split(whereSeparator: \.isWhitespace).last else { return fallbackName }

        return String(last.split(separator: "@").last ?? last)
    }

    // A name no session has: "serenity", then "serenity-2".
    private func freeSessionName(_ raw: String) -> String {
        let clean = PeerConfig.sanitizedName(raw)
        let base = clean.isEmpty ? fallbackName : clean
        let taken = Set([LocalHost] + GCTConfig.knownRemotes.map(\.name) + canvases.keys)
        guard taken.contains(base) else { return base }

        var n = 2
        while taken.contains("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }

    // MARK: Connect

    private func connect(to target: ConnectTarget) {
        if let known = knownRemote(target.address) {
            openSession(known.name)
            return
        }

        askToken(target, previous: "")
    }

    // ssh already decided who you are: nothing to ask.
    private func askToken(_ target: ConnectTarget, previous: String) {
        guard case .ticket = target.address else {
            dial(target, token: "")
            return
        }
        guard let window else { return }

        ConnectPrompts.token(for: target.address.shown, previous: previous, on: window) { [weak self] token in
            self?.dial(target, token: token)
        }
    }

    // Off-main: a host that doesn't answer takes the connect timeout to say so.
    private func dial(_ target: ConnectTarget, token: String) {
        var host = GCTRemoteHost(name: freeSessionName(target.name ?? defaultName(for: target.address)),
                                 token: token)
        switch target.address {
        case .ticket(let ticket): host.ticket = ticket
        case .ssh(let dest): host.ssh = dest
        }
        window?.title = "\(dialingTitle) \(target.address.shown)…"

        DispatchQueue.global(qos: .userInitiated).async { [weak self, host] in
            let outcome = Result { try HostHub.dial(host) }
            DispatchQueue.main.async { [weak self] in
                self?.dialed(outcome, host: host, target: target)
            }
        }
    }

    private func dialed(_ outcome: Result<CanvasConn, Error>, host: GCTRemoteHost, target: ConnectTarget) {
        refreshTitle()
        let conn: CanvasConn
        switch outcome {
        case .success(let made):
            conn = made
        case .failure(let error):
            guard let window else { return }

            ConnectPrompts.failed(address: target.address.shown, reason: "\(error)", on: window) { [weak self] in
                self?.askToken(target, previous: host.token)
            }
            return
        }

        // The name was free when the dial began; something may have taken it since.
        guard canvases[host.name] == nil else {
            conn.close()
            return
        }

        Recents.remember(target.address.text)
        GCTConfig.sessionOnly.append(host)
        canvases[host.name] = SessionCanvas()
        showWhenAttached = host.name
        hub.adopt(conn, as: host.name, delegate: self)
        refreshTitle()
        offerSave(host)
    }

    // MARK: Save

    private func offerSave(_ host: GCTRemoteHost) {
        guard SavePrefs.asks(for: SavePrefs.key(host)), let window else { return }

        // Let the switch to the new session settle first.
        DispatchQueue.main.asyncAfter(deadline: .now() + offerDelaySecs) { [weak self] in
            guard window.attachedSheet == nil else { return }

            ConnectPrompts.offerSave(name: host.name, on: window) { reply in
                self?.saveReplied(reply, host: host)
            }
        }
    }

    private func saveReplied(_ reply: SaveReply, host: GCTRemoteHost) {
        if reply.silenceAll {
            SavePrefs.silenceAll()
        }

        switch reply.answer {
        case .save:
            askDetails(for: host)
        case .notNow:
            break
        case .neverForHost:
            SavePrefs.silence(SavePrefs.key(host))
        }
    }

    private func askDetails(for host: GCTRemoteHost) {
        guard let window else { return }

        let taken = Set([LocalHost] + GCTConfig.current.remotes.map(\.name))
        DispatchQueue.main.async { [weak self] in
            ConnectPrompts.details(name: host.name, taken: taken, on: window) { [weak self] picked in
                self?.save(host, as: picked)
            }
        }
    }

    // A session is keyed by its name, so a different name means letting go of
    // the live one and attaching again under the saved one.
    private func save(_ host: GCTRemoteHost, as picked: HostDetails) {
        let entry = PeerHost(name: picked.name, ticket: host.ticket, token: host.token, ssh: host.ssh)
        do {
            try PeerConfig.append(entry, color: picked.color)
        } catch {
            guard let window else { return }

            ConnectPrompts.notice("Couldn't save to config.toml", error.localizedDescription, on: window)
            return
        }

        guard picked.name != host.name else {
            reloadConfig()
            GCTConfig.sessionOnly.removeAll { $0.name == host.name }
            return
        }

        GCTConfig.sessionOnly.removeAll { $0.name == host.name }
        detach(host.name)
        reloadConfig()
        attach(picked.name)
    }
}
