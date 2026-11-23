// "Connect to Session": a sheet in the style of Finder's Connect to Server.
// An address box on top, and under it the sessions you can reach without
// typing: the ones you have, and the daemons that announced themselves.
//
//   ┌ Connect to Session ──────────────────────────┐
//   │ [ 192.168.1.38:7420                      ⌄ ] │  ⌄ = what you connected to before
//   │ Sessions:                                    │
//   │ ┌──────────────────────────────────────────┐ │
//   │ │ serenity    10.0.0.7:7420    Saved       │ │  a click fills the box,
//   │ │ mac-studio  10.0.0.9:7420    On network  │ │  a double click connects
//   │ └──────────────────────────────────────────┘ │
//   │                         [ Cancel ] [Connect] │
//   └──────────────────────────────────────────────┘
//
// The sheet only collects an answer; what to do with it is the owner's.

import AppKit
import Common

private let sheetSize = NSSize(width: 480, height: 350)
private let sheetInset: CGFloat = 20
private let fieldHeight: CGFloat = 26
private let buttonHeight: CGFloat = 28
private let buttonGap: CGFloat = 12
private let rowHeight: CGFloat = 22
private let recentRows = 8
private let sheetTitle = "Connect to Session"
private let addressPlaceholder = "host or host:port"
private let listTitle = "Sessions:"
private let nameColumn = "name"
private let addressColumn = "address"
private let sourceColumn = "source"
private let emptyHint = "Nothing announced itself yet.\nA daemon started with --port shows up here."

// A session you can connect to without typing its address.
struct SessionChoice: Equatable {
    enum Source: String {
        case saved = "Saved"
        case attached = "Attached"
        case found = "On network"
    }

    let name: String
    let host: String
    let port: UInt16
    let source: Source

    var address: String { hostPort(host, port) }
}

// Where to connect, and the name the list gave it (nil = typed by hand).
struct ConnectTarget {
    let host: String
    let port: UInt16
    let name: String?

    var address: String { hostPort(host, port) }
}

// What goes in the address box: HostAddress.parse reads it back.
func hostPort(_ host: String, _ port: UInt16) -> String {
    let shown = host.contains(":") ? "[\(host)]" : host
    return "\(shown):\(port)"
}

final class ConnectSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate,
                          NSComboBoxDelegate, NSControlTextEditingDelegate {
    // The sheet is its own owner for as long as it is up.
    private static var open: ConnectSheet?

    private let window = NSWindow(contentRect: NSRect(origin: .zero, size: sheetSize),
                                  styleMask: [.titled], backing: .buffered, defer: false)
    private let address = NSComboBox(frame: .zero)
    private let table = NSTableView(frame: .zero)
    private let empty = NSTextField(wrappingLabelWithString: emptyHint)
    private let connect = NSButton(title: "Connect", target: nil, action: nil)

    private let saved: [SessionChoice]
    private var found = [SessionChoice]()
    // The row whose address is in the box, until the box is edited.
    private var picked: SessionChoice?
    private var result: ConnectTarget?
    private var syncing = false
    private var done: ((ConnectTarget?) -> Void)?

    private var rows: [SessionChoice] { saved + found }

    init(saved: [SessionChoice], recents: [String]) {
        self.saved = saved
        super.init()
        build(recents: recents)
    }

    func present(on parent: NSWindow, done: @escaping (ConnectTarget?) -> Void) {
        self.done = done
        Self.open = self

        parent.beginSheet(window) { [weak self] _ in
            self?.closed()
        }
        window.makeFirstResponder(address)
    }

    // The daemons heard on the network right now.
    func update(found fresh: [SessionChoice]) {
        guard fresh != found else { return }

        found = fresh
        syncing = true
        table.reloadData()
        if let picked, let at = rows.firstIndex(of: picked) {
            table.selectRowIndexes([at], byExtendingSelection: false)
        }
        syncing = false

        empty.isHidden = !rows.isEmpty
    }

    // MARK: Build

    private func build(recents: [String]) {
        guard let content = window.contentView else { return }

        let width = sheetSize.width - 2 * sheetInset
        let title = NSTextField(labelWithString: sheetTitle)
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        title.frame = NSRect(x: sheetInset, y: sheetSize.height - sheetInset - 18, width: width, height: 18)
        content.addSubview(title)

        address.frame = NSRect(x: sheetInset, y: title.frame.minY - 12 - fieldHeight,
                               width: width, height: fieldHeight)
        address.placeholderString = addressPlaceholder
        address.addItems(withObjectValues: recents)
        address.numberOfVisibleItems = recentRows
        address.completes = true
        address.delegate = self
        content.addSubview(address)

        let list = NSTextField(labelWithString: listTitle)
        list.frame = NSRect(x: sheetInset, y: address.frame.minY - 14 - 16, width: width, height: 16)
        content.addSubview(list)

        let scroll = NSScrollView(frame: NSRect(
            x: sheetInset, y: sheetInset + buttonHeight + buttonGap, width: width,
            height: list.frame.minY - 6 - (sheetInset + buttonHeight + buttonGap)))
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        content.addSubview(scroll)

        buildTable()
        empty.alignment = .center
        empty.textColor = .secondaryLabelColor
        empty.frame = scroll.frame.insetBy(dx: sheetInset, dy: 40)
        empty.isHidden = !rows.isEmpty
        content.addSubview(empty, positioned: .above, relativeTo: scroll)

        buildButtons(in: content)
    }

    private func buildTable() {
        table.headerView = nil
        table.rowHeight = rowHeight
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(connectPressed)

        for (id, width) in [(nameColumn, 150.0), (addressColumn, 170.0), (sourceColumn, 90.0)] {
            let column = NSTableColumn(identifier: .init(id))
            column.width = width
            table.addTableColumn(column)
        }
    }

    private func buildButtons(in content: NSView) {
        connect.frame = NSRect(x: sheetSize.width - sheetInset - 90, y: sheetInset, width: 90, height: buttonHeight)
        connect.bezelStyle = .rounded
        connect.keyEquivalent = "\r"
        connect.target = self
        connect.action = #selector(connectPressed)
        connect.isEnabled = false
        content.addSubview(connect)
        window.defaultButtonCell = connect.cell as? NSButtonCell

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelPressed))
        cancel.frame = NSRect(x: connect.frame.minX - buttonGap - 80, y: sheetInset, width: 80, height: buttonHeight)
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        content.addSubview(cancel)
    }

    // MARK: Answer

    @objc private func connectPressed() {
        guard let parsed = HostAddress.parse(address.stringValue) else {
            NSSound.beep()
            return
        }

        // The list's name only counts while the box still says what the row did.
        let name = picked?.address == address.stringValue ? picked?.name : nil
        result = ConnectTarget(host: parsed.host, port: parsed.port, name: name)
        close()
    }

    @objc private func cancelPressed() {
        close()
    }

    private func close() {
        window.sheetParent?.endSheet(window)
    }

    // The sheet is gone: hand the answer over and let go of it.
    private func closed() {
        let answer = result
        let finish = done
        done = nil
        Self.open = nil
        finish?(answer)
    }

    private func refreshEnabled() {
        connect.isEnabled = HostAddress.parse(address.stringValue) != nil
    }

    // MARK: Address box

    func controlTextDidChange(_ obj: Notification) {
        if picked?.address != address.stringValue {
            picked = nil
            table.deselectAll(nil)
        }
        refreshEnabled()
    }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        // The box hasn't taken the pick yet when this fires.
        if let recent = address.objectValueOfSelectedItem as? String {
            address.stringValue = recent
        }
        picked = nil
        refreshEnabled()
    }

    // MARK: List

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let id = column?.identifier.rawValue, rows.indices.contains(row) else { return nil }

        let choice = rows[row]
        let label: NSTextField
        switch id {
        case nameColumn:
            label = NSTextField(labelWithString: choice.name)
        case addressColumn:
            label = NSTextField(labelWithString: choice.address)
            label.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            label.textColor = .secondaryLabelColor
        default:
            label = NSTextField(labelWithString: choice.source.rawValue)
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = .tertiaryLabelColor
        }
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncing, rows.indices.contains(table.selectedRow) else { return }

        let choice = rows[table.selectedRow]
        picked = choice
        address.stringValue = choice.address
        refreshEnabled()
    }
}
