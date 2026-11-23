// "Connect to Session": attach a daemon that isn't in config.toml.
//
//   Session menu ┐
//   ⌘P last row  ┼─► ConnectSheet ─► token ─► dial ─► shown as a session
//   ⌘⇧P action   ┘   ▲                                    │
//   BeaconListener ──┘ daemons on the LAN                 └─► offer to save
//                                                              (config.toml)
//
// Until saved, the host lives in GCTConfig.sessionOnly: it reconnects like any
// session, but quitting forgets it. A host already known (config or this run)
// skips the token and just opens.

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
        "\(h.host.lowercased()):\(h.port)"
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
        GCTConfig.knownRemotes.map {
            SessionChoice(name: $0.name, host: $0.host, port: $0.port,
                          source: canvases[$0.name] != nil ? .attached : .saved)
        }
    }

    // Heard on the network and not already in the list above.
    private func foundChoices(_ hosts: [DiscoveredHost]) -> [SessionChoice] {
        hosts.filter { knownRemote(host: $0.address, port: $0.port) == nil }.map {
            SessionChoice(name: $0.name, host: $0.address, port: $0.port, source: .found)
        }
    }

    private func knownRemote(host: String, port: UInt16) -> GCTRemoteHost? {
        GCTConfig.knownRemotes.first { $0.port == port && $0.host.lowercased() == host.lowercased() }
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
        if let known = knownRemote(host: target.host, port: target.port) {
            openSession(known.name)
            return
        }

        askToken(target, previous: "")
    }

    private func askToken(_ target: ConnectTarget, previous: String) {
        guard let window else { return }

        ConnectPrompts.token(for: target.address, previous: previous, on: window) { [weak self] token in
            self?.dial(target, token: token)
        }
    }

    // Off-main: a host that doesn't answer takes the connect timeout to say so.
    private func dial(_ target: ConnectTarget, token: String) {
        let host = GCTRemoteHost(name: freeSessionName(target.name ?? target.host),
                                 host: target.host, port: target.port, token: token)
        window?.title = "\(dialingTitle) \(target.address)…"

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let conn = HostHub.dial(host)
            DispatchQueue.main.async { [weak self] in
                self?.dialed(conn, host: host, target: target)
            }
        }
    }

    private func dialed(_ conn: CanvasConn?, host: GCTRemoteHost, target: ConnectTarget) {
        refreshTitle()
        guard let conn else {
            guard let window else { return }

            ConnectPrompts.failed(address: target.address, on: window) { [weak self] in
                self?.askToken(target, previous: host.token)
            }
            return
        }

        // The name was free when the dial began; something may have taken it since.
        guard canvases[host.name] == nil else {
            conn.close()
            return
        }

        Recents.remember(target.address)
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
        let entry = PeerHost(name: picked.name, host: host.host, port: host.port,
                             token: host.token, proxy: picked.proxy)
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
