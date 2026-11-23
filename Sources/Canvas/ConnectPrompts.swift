// The small sheets after "Connect to Session" picks an address:
//
//   address ─► token ─► (connecting…) ─► failed? ─► token again
//                                     └► connected ─► offer to save ─► name / proxy / color
//
// Each only asks and hands the answer back; ConnectSession decides what it means.

import AppKit
import Common

private let fieldWidth: CGFloat = 260
private let fieldHeight: CGFloat = 24
private let rowGap: CGFloat = 8
private let paletteColors = 0...15
private let paletteTag = "palette:"

// What the person chose when asked to keep a host.
enum SaveAnswer {
    case save
    case notNow
    case neverForHost
}

struct SaveReply {
    let answer: SaveAnswer
    // "Don't ask again" was ticked: no host will be offered, ever.
    let silenceAll: Bool
}

struct HostDetails {
    let name: String
    let proxy: String
    let color: String
}

enum ConnectPrompts {
    // The daemon's token. Masked: it is a password.
    static func token(for address: String, previous: String, on window: NSWindow,
                      done: @escaping (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Token for \(address)"
        alert.informativeText = "The daemon's --token (or GCT_TOKEN). Leave it empty if it has none."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: fieldWidth, height: fieldHeight))
        field.stringValue = previous
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }

            done(field.stringValue)
        }
    }

    static func failed(address: String, on window: NSWindow, retry: @escaping () -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Couldn't connect to \(address)"
        alert.informativeText = "Nothing answered, or the token was wrong."
        alert.addButton(withTitle: "Try Again")
        alert.addButton(withTitle: "Cancel")

        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }

            retry()
        }
    }

    // Connected without a config entry: keep it?
    static func offerSave(name: String, on window: NSWindow, done: @escaping (SaveReply) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Add \(name) to your config?"
        alert.informativeText = "Saves its address and token to config.toml, so it is there in the Session menu after a relaunch."
        alert.addButton(withTitle: "Add to Config…")
        alert.addButton(withTitle: "Not Now")
        alert.addButton(withTitle: "Never for This Host")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again for any host"

        alert.beginSheetModal(for: window) { response in
            let silenceAll = alert.suppressionButton?.state == .on
            switch response {
            case .alertFirstButtonReturn:
                done(SaveReply(answer: .save, silenceAll: false))
            case .alertSecondButtonReturn:
                done(SaveReply(answer: .notNow, silenceAll: silenceAll))
            default:
                done(SaveReply(answer: .neverForHost, silenceAll: silenceAll))
            }
        }
    }

    // What to call it, and the optional rest. Asks again, with the reason, until it is valid.
    static func details(name: String, taken: Set<String>, on window: NSWindow,
                        proxy: String = "", color: String = "", problem: String? = nil,
                        done: @escaping (HostDetails) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Save to config"
        alert.informativeText = problem ?? "Proxy is an ssh jump host (user@bastion). Color is #rrggbb or palette:N; empty picks one."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let nameField = field(name)
        let proxyField = field(proxy, placeholder: "none")
        let colorField = field(color, placeholder: "auto")
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Name"), nameField],
            [NSTextField(labelWithString: "Proxy"), proxyField],
            [NSTextField(labelWithString: "Color"), colorField],
        ])
        grid.rowSpacing = rowGap
        grid.column(at: 0).xPlacement = .trailing
        grid.setFrameSize(grid.fittingSize)
        alert.accessoryView = grid
        alert.window.initialFirstResponder = nameField

        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }

            let picked = HostDetails(name: PeerConfig.sanitizedName(nameField.stringValue),
                                     proxy: proxyField.stringValue.trimmingCharacters(in: .whitespaces),
                                     color: colorField.stringValue.trimmingCharacters(in: .whitespaces))
            guard let complaint = Self.complaint(about: picked, taken: taken) else {
                done(picked)
                return
            }

            // The sheet must be gone before the next one comes up.
            DispatchQueue.main.async {
                Self.details(name: nameField.stringValue, taken: taken, on: window,
                        proxy: picked.proxy, color: picked.color, problem: complaint, done: done)
            }
        }
    }

    static func notice(_ title: String, _ detail: String, on window: NSWindow) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.beginSheetModal(for: window)
    }

    private static func field(_ text: String, placeholder: String = "") -> NSTextField {
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: fieldWidth, height: fieldHeight))
        f.stringValue = text
        f.placeholderString = placeholder
        return f
    }

    // Why this can't be saved, or nil when it can.
    private static func complaint(about d: HostDetails, taken: Set<String>) -> String? {
        guard !d.name.isEmpty else { return "The name needs letters, digits, or . _ -" }
        guard !taken.contains(d.name) else { return "\(d.name) is already a session." }
        guard d.color.isEmpty || isColor(d.color) else { return "Color is #rrggbb or palette:0 to palette:15." }

        return nil
    }

    private static func isColor(_ spec: String) -> Bool {
        guard spec.hasPrefix(paletteTag) else { return NSColor(gctHex: spec) != nil }

        return Int(spec.dropFirst(paletteTag.count)).map(paletteColors.contains) ?? false
    }
}
