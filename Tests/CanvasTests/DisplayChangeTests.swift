import AppKit
import CGhostty
import Common
import IOSurface
import Metal
import XCTest
@testable import GrandCentralTerminal

// Drive one live surface through display changes without moving the user's
// windows or requiring a second monitor on the test machine.
private final class DisplayWindow: NSWindow {
    var scale: CGFloat?
    override var backingScaleFactor: CGFloat { scale ?? super.backingScaleFactor }
    var shown = false
    override var isVisible: Bool { shown }
    override var occlusionState: NSWindow.OcclusionState { shown ? .visible : [] }

    func mouse(_ type: NSEvent.EventType, _ p: CGPoint, mods: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: mods, timestamp: 0,
            windowNumber: windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
    }

    func wheel(at p: CGPoint, phase: CGScrollPhase? = nil) throws -> NSEvent {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: phase == nil ? .line : .pixel,
                                          wheelCount: 1, wheel1: phase == nil ? 1 : -80, wheel2: 0, wheel3: 0))
        wheel.flags = []
        if let phase {
            wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        }
        wheel.location = CGPoint(x: p.x, y: screen.frame.maxY - p.y)
        return try XCTUnwrap(NSEvent(cgEvent: wheel))
    }
}

final class DisplayChangeTests: XCTestCase {
    @MainActor
    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    @MainActor
    private func makeTerminal() throws -> (DisplayWindow, CanvasView, PaneView, SurfaceHost) {
        guard MTLCreateSystemDefaultDevice() != nil, !NSScreen.screens.isEmpty else {
            throw XCTSkip("Needs a display and Metal")
        }
        _ = NSApplication.shared
        let win = DisplayWindow(contentRect: NSRect(x: -5000, y: -5000, width: 1280, height: 960),
                                styleMask: [.borderless], backing: .buffered, defer: false)
        win.scale = 2
        win.shown = true
        let canvas = CanvasView(frame: NSRect(origin: .zero, size: win.frame.size))
        win.contentView = canvas
        let app = GhosttyApp(delegate: canvas, loadUserConfig: false)
        canvas.setupTerminals(app)
        canvas.refreshCellMetrics(owner: LocalHost)
        let cells = try XCTUnwrap(canvas.cur.cells)
        let extent = cells.frame(cols: 100, rows: 37)
        let meta = PaneMeta(id: PaneID(), rect: Rect(x: 140, y: 110, w: extent.w, h: extent.h),
                            name: nil, cwd: "/", host: LocalHost, title: nil, exited: false)
        canvas.makePaneView(meta)
        let pane = try XCTUnwrap(canvas.panes[meta.id])
        let host = try XCTUnwrap(pane.host)
        waitUntil { host.reportedGrid == cells.terminalGrid(rect: meta.rect) }
        return (win, canvas, pane, host)
    }

    // A shell leaves scrolling to Ghostty. Read back real viewport rows
    // to catch a stuck selection or a wheel routed to the canvas instead.
    @MainActor
    func testShellScrollbackAfterWake() throws {
        let (win, canvas, pane, host) = try makeTerminal()
        defer { host.close() }
        let surface = try XCTUnwrap(host.surfaceIfOpen())
        let viewport = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false)
        func firstRow() throws -> Int {
            var text = ghostty_text_s()
            XCTAssertTrue(ghostty_surface_read_text(surface, viewport, &text))
            defer { ghostty_surface_free_text(surface, &text) }
            let bytes = Data(bytes: try XCTUnwrap(text.text), count: Int(text.text_len))
            let digits = String(decoding: bytes, as: UTF8.self).prefix(while: \.isNumber)
            return try XCTUnwrap(Int(digits))
        }
        var reports = ""
        host.connSend = { _, bytes in reports += String(decoding: bytes, as: UTF8.self) }
        let output = (1...1500).map { "\($0) sample output\r\n" }.joined()
        host.feed(Data((output + "\u{1b}[6n").utf8))
        waitUntil { reports.contains("R") }
        XCTAssertFalse(ghostty_surface_mouse_captured(surface))
        let bottom = try firstRow()
        let p = CGPoint(x: pane.frame.midX, y: pane.frame.midY)
        canvas.mouseDown(with: try win.mouse(.leftMouseDown, p))
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        let wheel = try win.wheel(at: CGPoint(x: p.x - 80, y: p.y + 50))
        canvas.scrollWheel(with: wheel)
        let previous = try firstRow()
        XCTAssertLessThan(previous, bottom)
        for _ in 0..<30 { canvas.scrollWheel(with: wheel) }
        XCTAssertLessThan(try firstRow(), previous - 29)
        XCTAssertFalse(host.hasSelection())
    }

    @MainActor
    func testPressAndScrollAcrossPaneLockAndRelease() throws {
        let (win, canvas, pane, host) = try makeTerminal()
        defer { host.close() }
        let surface = try XCTUnwrap(host.surfaceIfOpen())
        var reports = ""
        host.connSend = { _, bytes in reports += String(decoding: bytes, as: UTF8.self) }
        host.feed(Data("\u{1b}[?1049h\u{1b}[?1003h\u{1b}[?1006h".utf8))
        waitUntil { ghostty_surface_mouse_captured(surface) }
        let unlocked = pane.meta
        var locked = unlocked
        locked.hud = HudPlacement.from(unlocked.rect, in: NSRectOverlap.from(canvas.fitViewport))
        for target in [locked, unlocked] {
            let p = CGPoint(x: pane.frame.midX, y: pane.frame.midY)
            canvas.mouseDown(with: try win.mouse(.leftMouseDown, p))
            canvas.scrollWheel(with: try win.wheel(at: p, phase: .began))
            waitUntil { reports.contains("\u{1b}[<65;") }
            reports = ""
            // Moving the surface to a different layer changes which
            // handler will receive the next .changed and mouse-up.
            XCTAssertEqual(canvas.applyHudMeta(target), .taken)
            canvas.scrollWheel(with: try win.wheel(at: p, phase: .changed))
            canvas.mouseUp(with: try win.mouse(.leftMouseUp, p))
            waitUntil { reports.contains("m") && reports.contains("\u{1b}[<65;") }
            XCTAssertFalse(reports.contains("\u{1b}[<32;"), reports.debugDescription)
            reports = ""
        }
    }

    @MainActor
    func testDisplayChangesAfterLastNotification() throws {
        let (win, canvas, pane, host) = try makeTerminal()
        defer { host.close() }
        let app = try XCTUnwrap(canvas.ghosttyApp)
        let surface = try XCTUnwrap(host.surfaceIfOpen())
        let layer = try XCTUnwrap(pane.surfaceHostView.layer)
        let world = try XCTUnwrap(canvas.worldView.layer)
        let saved = Camera(offset: CGPoint(x: 51, y: -33), scale: 0.5)
        canvas.animateCamera(to: saved, duration: 0)
        let p = saved.worldToScreen(CGPoint(x: pane.frame.midX, y: pane.frame.midY))
        let wheel = try win.wheel(at: p)
        canvas.scrollWheel(with: wheel)  // Flush any pending display refresh.

        world.sublayerTransform = CATransform3DIdentity
        layer.contentsScale = host.scale == 1 ? 2 : 1
        canvas.scrollWheel(with: wheel)
        XCTAssertTrue(CATransform3DEqualToTransform(world.sublayerTransform, saved.transform()))
        XCTAssertEqual(layer.contentsScale, host.scale)

        // The window's final backing factor may be visible only on input.
        win.scale = 1
        let pixels = try XCTUnwrap(app.gridMetrics(scale: 1, fontSize: 0)?.pixels)
        canvas.scrollWheel(with: wheel)
        XCTAssertEqual(canvas.cur.cells?.cellPixels, pixels)
        waitUntil { host.reportedGrid?.cellPixels == pixels }

        // A delayed resize callback must not advertise a stale grid, even
        // if the user hasn't moved the mouse again yet.
        let grid = host.reportedGrid
        let size = ghostty_surface_size(surface)
        ghostty_surface_set_size(surface, 300, 160)
        waitUntil { ghostty_surface_size(surface).width_px == size.width_px }
        XCTAssertEqual(host.reportedGrid, grid)
        ghostty_surface_set_content_scale(surface, 2, 2)
        canvas.scrollWheel(with: wheel)
        XCTAssertEqual(ghostty_surface_size(surface).cell_width_px, size.cell_width_px)
        XCTAssertEqual(host.reportedGrid, grid)
    }

    @MainActor
    func testExistingTerminalAcrossDisplayChanges() throws {
        let (win, canvas, pane, host) = try makeTerminal()
        defer { host.close() }
        let app = try XCTUnwrap(canvas.ghosttyApp)
        let cells = try XCTUnwrap(canvas.cur.cells)
        let meta = pane.meta
        let surface = try XCTUnwrap(host.surfaceIfOpen())
        let layer = try XCTUnwrap(pane.surfaceHostView.layer)
        let world = try XCTUnwrap(canvas.worldView.layer)
        let originalFrame = pane.frame
        var reports = ""
        host.connSend = { _, bytes in reports += String(decoding: bytes, as: UTF8.self) }
        // Alternate screen with SGR mouse reporting, as used by Codex.
        host.feed(Data("\u{1b}[?1049h\u{1b}[?1003h\u{1b}[?1006h\u{1b}[?1007l".utf8))
        waitUntil { ghostty_surface_mouse_captured(surface) }

        func cellPoint(col: Double = 44, row: Double = 19) -> CGPoint {
            // Project a cell from the displayed layer, independently of the
            // camera inverse and frame math used by the event handlers.
            let size = ghostty_surface_size(surface)
            let cw = Double(size.cell_width_px), ch = Double(size.cell_height_px)
            let left = floor((Double(size.width_px) - Double(size.columns) * cw) / 2)
            let top = floor((Double(size.height_px) - Double(size.rows) * ch) / 2)
            let cell = CGPoint(x: (left + (col - 0.5) * cw) / layer.contentsScale,
                               y: layer.bounds.height - (top + (row - 0.5) * ch) / layer.contentsScale)
            return world.convert(cell, from: layer)
        }
        func scroll(at p: CGPoint, phase: CGScrollPhase? = nil) throws {
            canvas.scrollWheel(with: try win.wheel(at: p, phase: phase))
        }
        func verifyMouse(at p: CGPoint, file: StaticString = #filePath, line: UInt = #line) throws {
            reports = ""
            try scroll(at: p)
            canvas.mouseDown(with: try win.mouse(.leftMouseDown, p))
            canvas.mouseUp(with: try win.mouse(.leftMouseUp, p))
            waitUntil(file: file, line: line) { reports.contains("\u{1b}[<0;44;19m") }
            XCTAssertTrue(reports.contains("\u{1b}[<64;44;19M"), reports.debugDescription, file: file, line: line)
            XCTAssertTrue(reports.contains("\u{1b}[<0;44;19M"), reports.debugDescription, file: file, line: line)
        }
        func preciseScrollRows(at p: CGPoint) throws -> Int {
            reports = ""
            try scroll(at: p, phase: .began)
            // The release, queued after the wheel reports, fences the IO thread.
            canvas.mouseDown(with: try win.mouse(.leftMouseDown, p))
            canvas.mouseUp(with: try win.mouse(.leftMouseUp, p))
            waitUntil { reports.contains("\u{1b}[<0;44;19m") }
            return reports.components(separatedBy: "\u{1b}[<65;44;19M").count - 1
        }

        let nativeRows = try preciseScrollRows(at: cellPoint())
        XCTAssertGreaterThan(nativeRows, 0)
        canvas.animateCamera(to: Camera(offset: CGPoint(x: 51, y: -33), scale: 0.5), duration: 0)
        let saved = canvas.camera
        win.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(pane.syncRenderZoom(camera: saved.scale))
        XCTAssertNotEqual(host.scale, win.backingScaleFactor)
        try verifyMouse(at: cellPoint())
        XCTAssertEqual(try preciseScrollRows(at: cellPoint()), nativeRows)

        // A same-scale wake can leave the compositor's state out of sync
        // with the cached camera, layer scale and terminal dimensions.
        win.shown = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: win)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        world.sublayerTransform = CATransform3DIdentity
        layer.contentsScale = host.scale == 1 ? 2 : 1
        layer.contents = nil
        win.shown = true
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        waitUntil { CATransform3DEqualToTransform(world.sublayerTransform, saved.transform())
                    && layer.contentsScale == host.scale }
        XCTAssertEqual(canvas.camera, saved)
        XCTAssertEqual(pane.frame, originalFrame)
        XCTAssertEqual(host.zoom, saved.scale, accuracy: 1e-10)
        layer.displayIfNeeded()
        let image = try XCTUnwrap(layer.contents as? IOSurface)
        XCTAssertEqual(image.width, Int(ghostty_surface_size(surface).width_px))
        XCTAssertEqual(image.height, Int(ghostty_surface_size(surface).height_px))
        try verifyMouse(at: cellPoint())

        // A lock shortcut can lose its modifier release. The pointer hasn't
        // moved, but the next wheel tick must not be a Ctrl-wheel.
        let pointer = cellPoint()
        canvas.mouseMoved(with: try win.mouse(.mouseMoved, .zero))
        canvas.mouseMoved(with: try win.mouse(.mouseMoved, pointer, mods: .control))
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        try verifyMouse(at: pointer)

        // A final hover with the old modifiers may arrive *after* activation.
        canvas.mouseMoved(with: try win.mouse(.mouseMoved, .zero))
        canvas.mouseMoved(with: try win.mouse(.mouseMoved, pointer, mods: .control))
        try verifyMouse(at: pointer)

        // macOS may send the mouse-up to the lock screen instead of GCT.
        reports = ""
        canvas.mouseDown(with: try win.mouse(.leftMouseDown, pointer))
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        waitUntil { reports.contains("\u{1b}[<0;44;19m") }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        try verifyMouse(at: pointer)

        // No sleep notification, only the return. Sending (-1,-1) to a
        // surface with a stuck button produces a drag to the top left.
        reports = ""
        canvas.mouseDown(with: try win.mouse(.leftMouseDown, pointer))
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        try scroll(at: pointer)
        waitUntil { reports.contains("\u{1b}[<64;44;19M") }
        XCTAssertTrue(reports.contains("\u{1b}[<0;44;19m"), reports.debugDescription)
        XCTAssertFalse(reports.contains("\u{1b}[<32;"), reports.debugDescription)

        // A session can be parked before AppKit delivers the release.
        reports = ""
        canvas.mouseDown(with: try win.mouse(.leftMouseDown, pointer))
        canvas.parkViewed()
        canvas.showViewed(canvas.viewedCanvas)
        try scroll(at: pointer)
        waitUntil { reports.contains("\u{1b}[<64;44;19M") }
        XCTAssertTrue(reports.contains("\u{1b}[<0;44;19m"), reports.debugDescription)
        XCTAssertFalse(reports.contains("\u{1b}[<32;"), reports.debugDescription)

        canvas.toggleZoomPane()
        win.setContentSize(NSSize(width: 960, height: 700))
        canvas.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.frame, canvas.fitViewport)
        XCTAssertEqual(pane.meta.rect, meta.rect)
        waitUntil { host.reportedGrid == cells.terminalGrid(rect: NSRectOverlap.from(canvas.fitViewport)) }
        let fullscreenPoint = cellPoint()
        try verifyMouse(at: fullscreenPoint)

        // A trackpad gesture on the titlebar may never end before lock.
        // Some devices resume with .changed and need a fresh hit test.
        reports = ""
        try scroll(at: CGPoint(x: pane.frame.midX, y: pane.frame.maxY - 8), phase: .began)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        try scroll(at: fullscreenPoint, phase: .changed)
        waitUntil { reports.contains("\u{1b}[<65;44;19M") }

        // A late surface resize with the same view bounds must not survive
        // a wake just because the cached request still matches the view.
        ghostty_surface_set_size(surface, 800, 600)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        // Input may arrive before the queued screen refresh has run.
        try verifyMouse(at: fullscreenPoint)
        XCTAssertEqual(ghostty_surface_size(surface).width_px, UInt32(layer.bounds.width * host.scale))

        // The same mismatch can happen after the last wake notification.
        // Outside the stale grid Ghostty drops scroll and clamps the click.
        let fullscreenGrid = host.reportedGrid
        ghostty_surface_set_size(surface, 300, 160)
        try verifyMouse(at: fullscreenPoint)
        XCTAssertEqual(host.reportedGrid, fullscreenGrid)
        XCTAssertEqual(ghostty_surface_size(surface).height_px, UInt32(layer.bounds.height * host.scale))

        // A real drag survives a display refresh without a phantom trip
        // to (1,1) when the modifiers change.
        reports = ""
        let end = cellPoint(col: 50, row: 22)
        canvas.mouseDown(with: try win.mouse(.leftMouseDown, fullscreenPoint))
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: win)
        canvas.mouseDragged(with: try win.mouse(.leftMouseDragged, end, mods: .control))
        canvas.mouseUp(with: try win.mouse(.leftMouseUp, end, mods: .control))
        waitUntil { reports.contains("\u{1b}[<16;50;22m") }
        XCTAssertTrue(reports.contains("\u{1b}[<48;50;22M"), reports.debugDescription)
        XCTAssertFalse(reports.contains(";1;1M"), reports.debugDescription)

        // Use the green titlebar button as drawn after the resize.
        let barHeight = PaneView.titleBarHeight
        let dot = TitleControlsLayout(barHeight: barHeight).frame(of: .zoom)
        let button = world.convert(CGPoint(x: dot.midX, y: pane.bounds.height - barHeight + dot.midY),
                                   from: try XCTUnwrap(pane.layer))
        canvas.mouseDown(with: try win.mouse(.leftMouseDown, button))
        canvas.mouseUp(with: try win.mouse(.leftMouseUp, button))
        XCTAssertFalse(pane.isZoomed)
        XCTAssertEqual(pane.frame, originalFrame)
        XCTAssertEqual(canvas.camera, saved)

        for scale: CGFloat in [1, 2] {
            win.scale = scale
            NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: win)
            let pixels = try XCTUnwrap(app.gridMetrics(scale: scale, fontSize: 0)?.pixels)
            if scale == 2 {
                // Flush layout in the same turn, before the IO callback.
                // Zooming now would discard the new native pixel metrics.
                canvas.mouseMoved(with: try win.mouse(.mouseMoved, .zero))
                XCTAssertFalse(pane.syncRenderZoom(camera: saved.scale))
            }
            waitUntil { canvas.cur.cells?.cellPixels == pixels && host.reportedGrid?.cellPixels == pixels }
            XCTAssertEqual(host.reportedGrid, canvas.cur.cells?.terminalGrid(rect: meta.rect))
            XCTAssertTrue(pane.syncRenderZoom(camera: saved.scale))
            XCTAssertEqual(layer.contentsScale, host.scale)
            XCTAssertEqual(ghostty_surface_size(surface).width_px, UInt32(layer.bounds.width * host.scale))
            XCTAssertEqual(ghostty_surface_size(surface).height_px, UInt32(layer.bounds.height * host.scale))
            try verifyMouse(at: cellPoint())
        }

        // A transient empty view must never shrink the terminal to one cell.
        host.resize(points: .zero, backing: win.backingScaleFactor)
        XCTAssertEqual(ghostty_surface_size(surface).columns, 100)
        XCTAssertEqual(ghostty_surface_size(surface).rows, 37)
    }
}
