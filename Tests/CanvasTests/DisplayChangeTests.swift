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
}

final class DisplayChangeTests: XCTestCase {
    @MainActor
    func testExistingTerminalAcrossDisplayChanges() throws {
        guard MTLCreateSystemDefaultDevice() != nil, let screen = NSScreen.screens.first else {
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
        defer { host.close() }
        let surface = try XCTUnwrap(host.surfaceIfOpen())
        let layer = try XCTUnwrap(pane.surfaceHostView.layer)
        let world = try XCTUnwrap(canvas.worldView.layer)
        let originalFrame = pane.frame
        var reports = ""
        host.connSend = { _, bytes in reports += String(decoding: bytes, as: UTF8.self) }
        func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(2)
            while !condition(), Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            XCTAssertTrue(condition(), file: file, line: line)
        }
        waitUntil { host.reportedGrid == cells.terminalGrid(rect: meta.rect) }
        // Alternate screen with SGR mouse reporting, as used by Codex.
        host.feed(Data("\u{1b}[?1049h\u{1b}[?1003h\u{1b}[?1006h\u{1b}[?1007l".utf8))
        waitUntil { ghostty_surface_mouse_captured(surface) }

        func cellPoint() -> CGPoint {
            // Project a cell from the displayed layer, independently of the
            // camera inverse and frame math used by the event handlers.
            let size = ghostty_surface_size(surface)
            let cw = Double(size.cell_width_px), ch = Double(size.cell_height_px)
            let left = floor((Double(size.width_px) - Double(size.columns) * cw) / 2)
            let top = floor((Double(size.height_px) - Double(size.rows) * ch) / 2)
            let cell = CGPoint(x: (left + 43.5 * cw) / layer.contentsScale,
                               y: layer.bounds.height - (top + 18.5 * ch) / layer.contentsScale)
            return world.convert(cell, from: layer)
        }
        func mouse(_ type: NSEvent.EventType, _ p: CGPoint, mods: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: mods, timestamp: 0,
                windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
        }
        func scroll(at p: CGPoint, phase: CGScrollPhase? = nil) throws {
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: phase == nil ? .line : .pixel,
                                              wheelCount: 1, wheel1: phase == nil ? 1 : -80, wheel2: 0, wheel3: 0))
            wheel.flags = []
            if let phase {
                wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            }
            wheel.location = CGPoint(x: p.x, y: screen.frame.maxY - p.y)
            canvas.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
        }
        func verifyMouse(at p: CGPoint, file: StaticString = #filePath, line: UInt = #line) throws {
            reports = ""
            try scroll(at: p)
            canvas.mouseDown(with: try mouse(.leftMouseDown, p))
            canvas.mouseUp(with: try mouse(.leftMouseUp, p))
            waitUntil(file: file, line: line) { reports.contains("\u{1b}[<0;44;19m") }
            XCTAssertTrue(reports.contains("\u{1b}[<64;44;19M"), reports.debugDescription, file: file, line: line)
            XCTAssertTrue(reports.contains("\u{1b}[<0;44;19M"), reports.debugDescription, file: file, line: line)
        }

        canvas.animateCamera(to: Camera(offset: CGPoint(x: 51, y: -33), scale: 0.5), duration: 0)
        let saved = canvas.camera
        win.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(pane.syncRenderZoom(camera: saved.scale))
        XCTAssertNotEqual(host.scale, win.backingScaleFactor)
        try verifyMouse(at: cellPoint())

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
        canvas.mouseMoved(with: try mouse(.mouseMoved, .zero))
        canvas.mouseMoved(with: try mouse(.mouseMoved, pointer, mods: .control))
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        try verifyMouse(at: pointer)

        // macOS may send the mouse-up to the lock screen instead of GCT.
        reports = ""
        canvas.mouseDown(with: try mouse(.leftMouseDown, pointer))
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        waitUntil { reports.contains("\u{1b}[<0;44;19m") }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        try verifyMouse(at: pointer)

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

        // Use the green titlebar button as drawn after the resize.
        let barHeight = PaneView.titleBarHeight
        let dot = TitleControlsLayout(barHeight: barHeight).frame(of: .zoom)
        let button = world.convert(CGPoint(x: dot.midX, y: pane.bounds.height - barHeight + dot.midY),
                                   from: try XCTUnwrap(pane.layer))
        canvas.mouseDown(with: try mouse(.leftMouseDown, button))
        canvas.mouseUp(with: try mouse(.leftMouseUp, button))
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
                canvas.mouseMoved(with: try mouse(.mouseMoved, .zero))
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
