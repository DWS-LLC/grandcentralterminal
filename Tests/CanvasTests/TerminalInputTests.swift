import AppKit
import CGhostty
import Common
import Metal
import XCTest
@testable import GrandCentralTerminal

final class TerminalInputTests: XCTestCase {
    func testScrollGestureKeepsItsOwnerUntilClickOrNewGesture() {
        var scroll = ScrollGesture()
        let pane = ScrollGesture.Target.terminal(PaneID())
        XCTAssertEqual(scroll.target(phase: .began, momentum: []) { .canvas }, .canvas)
        XCTAssertEqual(scroll.target(phase: .ended, momentum: []) { pane }, .canvas)
        XCTAssertEqual(scroll.target(phase: [], momentum: .began) { pane }, .canvas)
        scroll.cancel()
        XCTAssertNil(scroll.target(phase: [], momentum: .changed) { pane })
        XCTAssertEqual(scroll.target(phase: .changed, momentum: []) { pane }, pane)
        XCTAssertNil(scroll.target(phase: .cancelled, momentum: []) { .canvas })
        XCTAssertEqual(scroll.target(phase: [], momentum: []) { .canvas }, .canvas)
        XCTAssertEqual(scroll.target(phase: [], momentum: []) { pane }, pane)
    }

    // An offscreen window gives Ghostty a real backing scale and AppKit
    // coordinate system. No daemon, installed app or user config is needed.
    @MainActor
    func testTerminalGridAndMouseReportingAcrossCameraChanges() throws {
        guard MTLCreateSystemDefaultDevice() != nil, let screen = NSScreen.screens.first else {
            throw XCTSkip("Needs a display and Metal")
        }
        _ = NSApplication.shared
        let win = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 1200, height: 900),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        let canvas = CanvasView(frame: NSRect(origin: .zero, size: win.frame.size))
        win.contentView = canvas
        canvas.setupTerminals(GhosttyApp(delegate: canvas, loadUserConfig: false))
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
        var reports = ""
        host.connSend = { _, bytes in reports += String(decoding: bytes, as: UTF8.self) }

        func waitUntil(_ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(2)
            while !condition(), Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            XCTAssertTrue(condition())
        }
        func mouse(_ type: NSEvent.EventType, at p: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0,
                               windowNumber: win.windowNumber, context: nil, eventNumber: 1,
                               clickCount: 1, pressure: 0)!
        }

        XCTAssertEqual(ghostty_surface_size(surface).columns, 100)
        XCTAssertEqual(ghostty_surface_size(surface).rows, 37)
        let pixels = try XCTUnwrap(cells.cellPixels)
        let startup = cells.terminalGrid(rect: meta.rect)
        waitUntil { host.reportedGrid == startup }
        XCTAssertEqual(startup.pixelWidth, 100 * pixels.width)
        XCTAssertEqual(startup.pixelHeight, 37 * pixels.height)

        // An actual Kitty graphics query must make the round trip through
        // the same external backend that carries terminal input.
        host.feed(Data("\u{1b}_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\u{1b}\\".utf8))
        waitUntil { reports.contains("\u{1b}_Gi=31;OK\u{1b}\\") }
        host.feed(Data("\u{1b}[?1049h\u{1b}[?1002h\u{1b}[?1006h".utf8))
        waitUntil { ghostty_surface_mouse_captured(surface) }

        // A pan can leave the last hover outside the terminal. The very
        // first wheel tick needs the position from the scroll event.
        let a = CGPoint(x: 25, y: 25), b = CGPoint(x: 48, y: 38)
        canvas.mouseMoved(with: mouse(.mouseMoved, at: a))
        canvas.mouseDown(with: mouse(.leftMouseDown, at: a))
        canvas.mouseDragged(with: mouse(.leftMouseDragged, at: b))
        canvas.mouseUp(with: mouse(.leftMouseUp, at: b))
        let p = canvas.camera.worldToScreen(CGPoint(x: pane.frame.midX, y: pane.frame.midY))
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                          wheel1: 1, wheel2: 0, wheel3: 0))
        wheel.location = CGPoint(x: p.x, y: screen.frame.maxY - p.y)
        canvas.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
        waitUntil { reports.contains("\u{1b}[<64;") }

        canvas.animateCamera(to: Camera(offset: CGPoint(x: -500, y: 0), scale: 1), duration: 0.25)
        canvas.mouseDown(with: mouse(.leftMouseDown, at: p))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        canvas.mouseUp(with: mouse(.leftMouseUp, at: p))
        waitUntil { reports.hasSuffix("m") }
        let clicks = reports.split(separator: "\u{1b}").filter { $0.hasPrefix("[<0;") }
        XCTAssertEqual(clicks.count, 2)
        XCTAssertEqual(clicks.first?.dropLast(), clicks.last?.dropLast())

        for (zoom, cols, rows) in [(0.63, 120, 45), (1.33, 100, 37), (2.0, 80, 24)] {
            let before = host.reportedGrid
            pane.syncRenderZoom(camera: zoom)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            XCTAssertEqual(host.reportedGrid, before)
            let size = cells.frame(cols: cols, rows: rows)
            pane.setRect(NSRect(x: 140, y: 110, width: size.w, height: size.h), notifySurface: true)
            XCTAssertEqual(Int(ghostty_surface_size(surface).columns), cols)
            XCTAssertEqual(Int(ghostty_surface_size(surface).rows), rows)
            waitUntil { host.reportedGrid == cells.terminalGrid(rect: pane.meta.rect) }
        }

        var floating = pane.meta
        floating.floating = true
        pane.update(meta: floating)
        var other = meta
        other.id = PaneID()
        let behind = PaneView(meta: other)
        canvas.panes[behind.id] = behind
        canvas.zOrder.append(behind.id)
        canvas.worldView.addSubview(behind)
        canvas.focusPane(behind.id)
        XCTAssertTrue(canvas.worldView.subviews.last === pane)
        canvas.mouseDown(with: mouse(.leftMouseDown, at: p))
        canvas.mouseUp(with: mouse(.leftMouseUp, at: p))
        XCTAssertEqual(canvas.focusedID, pane.id)
    }
}
