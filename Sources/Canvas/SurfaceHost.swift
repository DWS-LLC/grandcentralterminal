// Per-pane binding to a libghostty surface with an EXTERNAL termio backend:
// the daemon owns the PTY, we own rendering + VT state in-process.

import AppKit
import CGhostty
import Common

final class SurfaceHost: @unchecked Sendable {
    let paneID: PaneID
    weak var delegate: (any GhosttyAppDelegate)?
    // Set by CanvasView: keystrokes/encoded input -> daemon socket.
    var connSend: ((PaneID, Data) -> Void)?
    // Fires on real user input only (key/text), never on terminal auto-replies.
    var userInput: ((PaneID) -> Void)?

    private var surfaceStore: UnsafeMutableRawPointer?
    // Content scale the surface was last configured with; divides pixel
    // metrics back into points.
    private(set) var scale: Double
    // Only a change of frame or display can resize the native grid.
    // Camera zoom changes the rendering scale without changing the grid.
    private var backingScale = 0.0
    private var contentSize = CGSize.zero
    private(set) var zoom = 1.0
    private weak var hostView: NSView?
    private var pointerMods: ghostty_input_mods_e?
    private var buttonDown = false
    // What the click being delivered means for a link under it.
    private(set) var clickIntent = LinkIntent.open
    // Last occlusion state from the canvas; zoom re-renders hide and restore it.
    private var visible = true
    private let lock = NSLock()
    // Grid last reported to the daemon. The first committed grid attaches
    // the pane. Subsequent changes resize the PTY.
    private(set) var reportedGrid: TerminalGrid?
    // Serial queue contract: ghostty_surface_write_output must be
    // serialized per surface. All feeds go through here.
    private let feedQueue = DispatchQueue(label: "gct.surface.feed")

    // fontSize: inherited zoom in points (0 = config default).
    init(paneID: PaneID, hostView: NSView, scale: Double, app: UnsafeMutableRawPointer?,
         delegate: any GhosttyAppDelegate, fontSize: Float = 0) {
        self.paneID = paneID
        self.delegate = delegate
        self.scale = scale
        self.hostView = hostView

        var cfg = ghostty_surface_config_new()
        cfg.platform_tag = GHOSTTY_PLATFORM_MACOS
        cfg.platform.macos.nsview = Unmanaged.passUnretained(hostView).toOpaque()
        cfg.userdata = Unmanaged.passUnretained(self).toOpaque()
        cfg.scale_factor = scale
        cfg.font_size = fontSize
        cfg.backend_type = GHOSTTY_BACKEND_EXTERNAL
        cfg.write_callback = { surface, data, len in
            guard len > 0, let host = SurfaceHost.from(surface) else { return }
            let bytes = Data(bytes: data, count: Int(len))  // copy before hops
            // Ghostty writes on its IO thread. The hub's pane/connection
            // maps are owned by the main thread, including during reconnect.
            DispatchQueue.main.async { [weak host] in
                guard let host, host.surfaceIfOpen() != nil else { return }
                host.connSend?(host.paneID, bytes)
            }
        }
        cfg.resize_callback = { surface, cols, rows, _, _ in
            guard let host = SurfaceHost.from(surface) else { return }
            DispatchQueue.main.async {
                host.reportIfMoved(cols, rows)
            }
        }

        // ghostty_surface_new is main-thread only.
        assert(Thread.isMainThread)
        guard let app else { fatalError("ghostty app missing") }
        surfaceStore = ghostty_surface_new(app, &cfg)
        guard surfaceStore != nil else {
            fatalError("ghostty_surface_new failed")
        }
    }

    static func from(_ surface: UnsafeMutableRawPointer?) -> SurfaceHost? {
        guard let surface, let ud = ghostty_surface_userdata(surface) else { return nil }
        return Unmanaged<SurfaceHost>.fromOpaque(ud).takeUnretainedValue()
    }

    func surfaceIfOpen() -> UnsafeMutableRawPointer? {
        lock.withLock { surfaceStore }
    }

    // MARK: IO (thread-safe)

    func feed(_ data: Data) {
        // Called from the socket reader thread; serialize onto feedQueue.
        feedQueue.async { [weak self] in
            guard let self, let s = self.surfaceIfOpen() else { return }
            data.withUnsafeBytes { raw in
                ghostty_surface_write_output(s, raw.baseAddress!
                    .assumingMemoryBound(to: CChar.self), UInt(raw.count))
            }
        }
    }

    // MARK: Main-thread surface API

    // A scale that preserved the old grid can be off by a cell at the new
    // size. Size at the display scale first, then let renderZoom sharpen it.
    func resize(points: CGSize, backing: Double) {
        assert(Thread.isMainThread)
        // A temporarily absent display or empty view isn't a 1x1 terminal.
        guard points.width > 0, points.height > 0, backing >= 1 else { return }
        guard contentSize != points || backingScale != backing else { return }
        contentSize = points
        backingScale = backing
        useNativeScale()
    }

    // AppKit can reset the hosted layer even when the view size and backing
    // scale are unchanged. The Metal drawable uses layer.contentsScale and
    // mouse reporting uses Ghostty's content scale. Keep both at the last
    // successful raster scale, including any grid-preserving zoom nudge.
    func refreshDisplay() {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen(), let view = hostView, backingScale > 0 else { return }
        if let number = view.window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            ghostty_surface_set_display_id(s, number.uint32Value)
        }
        syncGeometry(s)
        pointerMods = nil
        guard visible else { return }
        ghostty_surface_refresh(s)
        view.layer?.setNeedsDisplay()
    }

    private func useNativeScale() {
        guard let s = surfaceIfOpen(), backingScale > 0 else { return }
        ghostty_surface_hold_resize(s, true)
        syncGeometry(s, at: backingScale)
        ghostty_surface_hold_resize(s, false)
        zoom = 1
    }

    // Same as cmd-+ / cmd--: ghostty regrids the surface and the resize
    // callback tells the daemon. Negative shrinks; nil resets to the
    // configured size.
    func adjustFont(by points: Double?) {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen() else { return }
        if zoom != 1 { useNativeScale() }

        var action = "reset_font_size"
        if let points {
            action = points > 0 ? "increase_font_size:\(points)" : "decrease_font_size:\(-points)"
        }
        if !ghostty_surface_binding_action(s, action, UInt(action.utf8.count)) {
            NSLog("[gct] font action refused: \(action)")
        }
    }

    // The renderer changes size synchronously, but the terminal coalesces
    // resizes on its IO thread. Don't replay output into its startup grid
    // or let an obsolete callback resize the PTY ahead of the emulator.
    private func reportIfMoved(_ cols: UInt16, _ rows: UInt16) {
        guard let s = surfaceIfOpen(), backingScale > 0 else { return }
        syncGeometry(s)
        guard let g = grid(), g.cols == cols, g.rows == rows else { return }
        // Zoom re-rasterizes the same cells. Only report native pixels,
        // including a display scale change that kept the grid dimensions.
        if zoom != 1 {
            if reportedGrid?.cols != cols || reportedGrid?.rows != rows {
                useNativeScale()
            }
            return
        }
        guard g != reportedGrid else { return }
        let initial = reportedGrid == nil
        reportedGrid = g
        delegate?.surfaceResize(self, g, initial: initial)
    }

    private func grid() -> TerminalGrid? {
        guard let s = surfaceIfOpen() else { return nil }
        let size = ghostty_surface_size(s)
        return TerminalGrid(cols: size.columns, rows: size.rows,
                            cellPixels: CellPixels(width: size.cell_width_px, height: size.cell_height_px))
    }

    // Content scales tried around the ideal one, in order (fractions).
    // Cell pixels are whole numbers, so the exact camera scale can shift
    // the grid by a column; a nudge of a few percent keeps it.
    private static let scaleNudges: [Double] =
        [0, 0.005, -0.005, 0.01, -0.01, 0.015, -0.015, 0.02, -0.02, 0.03, -0.03, 0.04, -0.04]
    private static let unitZoomTolerance = 0.01

    enum ZoomFit { case applied, gridUnstable }

    // Vector zoom: re-render at `base * zoom` (fonts re-rasterized, not
    // magnified). The layer is the IOSurface itself and its drawable is
    // bounds * contentsScale, so the layer scale follows. The grid must
    // not change (a SIGWINCH per zoom step would redraw tmux): probe
    // nearby scales until it matches, else restore and report unstable.
    func renderZoom(_ zoom: Double, base: Double, points: CGSize) -> ZoomFit {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen(), let target = grid(),
              points == contentSize, base == backingScale else { return .gridUnstable }
        // Give a pending native resize its IO callback first. A display
        // change can alter only the pixel metrics, leaving cols/rows equal.
        if self.zoom == 1, target != reportedGrid { return .gridUnstable }

        // No flashing: while probing, the renderer is told it is hidden so
        // it draws nothing mid-probe (its mailbox applies font + size in
        // order, then the visible message redraws once with the final
        // state); one CATransaction so the layer commits once; the old
        // frame is stretched to the new bounds until the new one lands.
        ghostty_surface_set_occlusion(s, false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostView?.layer?.contentsGravity = .resize

        // Probes never reach the terminal: each scale change passes through
        // transient grids (new scale at old pixels = cols / zoom), and a
        // reflow there is lossy. The program never gets a SIGWINCH to
        // repaint, so its cursor math drifts (doubled lines, cursor a row
        // low). Release sends only the final size.
        ghostty_surface_hold_resize(s, true)
        defer {
            ghostty_surface_hold_resize(s, false)
            CATransaction.commit()
            ghostty_surface_set_occlusion(s, visible)
            restoreGravityLater()
        }

        // Back at 1x: exact backing scale, whatever grid that yields.
        if abs(zoom - 1) < Self.unitZoomTolerance {
            syncGeometry(s, at: base)
            self.zoom = 1
            return .applied
        }

        let prior = scale
        for nudge in Self.scaleNudges {
            let candidate = base * zoom * (1 + nudge)
            guard candidate >= 1 else { continue } // Ghostty clamps smaller scales to 1.
            syncGeometry(s, at: candidate)
            guard let g = grid(), g.cols == target.cols, g.rows == target.rows else { continue }

            self.zoom = zoom
            return .applied
        }

        syncGeometry(s, at: prior)
        return .gridUnstable
    }

    // ghostty pins top-left gravity so resizes never stretch; put it back
    // once the re-rendered frame has had time to land.
    private static let gravityRestoreDelay: TimeInterval = 0.3
    private var gravityWork: DispatchWorkItem?

    private func restoreGravityLater() {
        gravityWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.hostView?.layer?.contentsGravity = .topLeft
        }
        gravityWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.gravityRestoreDelay, execute: work)
    }

    // A late resize can outlive the last display notification. Reassert
    // the committed geometry before advertising a grid or sending input.
    // Ghostty skips unchanged DPI and pixel sizes internally. Outside a
    // stale grid it drops wheel events and clamps clicks to the edge.
    private func syncGeometry(_ s: UnsafeMutableRawPointer, at newScale: Double? = nil) {
        guard backingScale > 0 else { return }
        if let newScale { scale = newScale }
        if let layer = hostView?.layer, layer.contentsScale != scale {
            layer.contentsScale = scale
        }
        ghostty_surface_set_content_scale(s, scale, scale)
        ghostty_surface_set_size(s, UInt32(max(1, contentSize.width * scale)),
                                 UInt32(max(1, contentSize.height * scale)))
    }

    // Current grid + cell metrics. Cell pixels are at the surface's
    // content scale; divide by `scale` for points. Nil while closed or
    // before the font metrics exist.
    func surfaceMetrics() -> (cols: UInt16, rows: UInt16,
                              cellWidth: Double, cellHeight: Double)? {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen() else { return nil }
        let size = ghostty_surface_size(s)
        guard size.cell_width_px > 0, size.cell_height_px > 0, scale > 0 else {
            return nil
        }
        return (size.columns, size.rows,
                Double(size.cell_width_px) / scale, Double(size.cell_height_px) / scale)
    }

    // Renderer pause: ghostty stops the surface's DisplayLink while
    // occluded (zero presents, VT keeps flowing). Drive from canvas
    // visibility: off-screen panes, miniaturized/hidden window.
    // Per-surface light/dark: ghostty re-resolves a conditional theme.
    func setColorScheme(_ scheme: ColorScheme) {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen() else { return }
        ghostty_surface_set_color_scheme(s, scheme.ghostty)
    }

    func setOcclusion(_ visible: Bool) {
        assert(Thread.isMainThread)
        self.visible = visible
        guard let s = surfaceIfOpen() else { return }
        ghostty_surface_set_occlusion(s, visible)
    }

     func setFocus(_ focused: Bool) {
         assert(Thread.isMainThread)
         guard let s = surfaceIfOpen() else { return }
         ghostty_surface_set_focus(s, focused)
     }

    // macOS virtual keycodes of modifier-only keys (shift, ctrl, alt,
    // cmd, caps lock, fn): pressing them is not typing.
    private static let modifierKeycodes: Set<UInt32> =
        [0x36, 0x37, 0x38, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x3F]

    // Typing = a key press/repeat that isn't a bare modifier or a Cmd
    // shortcut (Cmd+C, Cmd+Tab are app actions, not input to the pane).
    private static func isTyping(_ event: ghostty_input_key_s) -> Bool {
        if event.action == GHOSTTY_ACTION_RELEASE { return false }
        if event.mods.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0 { return false }
        return !modifierKeycodes.contains(event.keycode)
    }

    func key(_ event: ghostty_input_key_s) -> Bool {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen() else { return false }
        if pointerMods != event.mods { pointerMods = nil }
        if Self.isTyping(event) {
            userInput?(paneID)
        }
        return ghostty_surface_key(s, event)
    }

    func text(_ str: String) {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen(), !str.isEmpty else { return }
        userInput?(paneID)
        str.withCString { ptr in
            ghostty_surface_text(s, ptr, UInt(strlen(ptr)))
        }
    }

    // Paste with ghostty's paste protection: unsafe text (newlines, control
    // chars) asks for confirmation through the clipboard confirm callback.
    func paste(_ str: String) {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen(), !str.isEmpty else { return }
        userInput?(paneID)
        str.withCString { ptr in
            ghostty_surface_paste_text(s, ptr, UInt(strlen(ptr)))
        }
    }

    func mouseButton(_ state: ghostty_input_mouse_state_e,
                     _ button: ghostty_input_mouse_button_e,
                     _ mods: ghostty_input_mods_e) {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen() else { return }
        buttonDown = state == GHOSTTY_MOUSE_PRESS
        let armed = linkMods(s, mods)
        pointerMods = armed
        // Ghostty calls back with the link from inside this call.
        clickIntent = armed == mods ? .open : .preview
        defer { clickIntent = .open }
        _ = ghostty_surface_mouse_button(s, state, button, armed)
    }

    // Ghostty finds links under ⌘ alone, so ⇧⌘ goes in as ⌘. Except while a
    // program has the mouse: there ⇧ is what takes it back, and ⇧⌘-click is
    // the only way to open a link at all.
    private func linkMods(_ s: UnsafeMutableRawPointer, _ mods: ghostty_input_mods_e) -> ghostty_input_mods_e {
        let shift = GHOSTTY_MODS_SHIFT.rawValue
        let cmd = GHOSTTY_MODS_SUPER.rawValue
        let other = GHOSTTY_MODS_CTRL.rawValue | GHOSTTY_MODS_ALT.rawValue
        guard mods.rawValue & (shift | cmd | other) == shift | cmd,
              !ghostty_surface_mouse_captured(s) else { return mods }

        return ghostty_input_mods_e(mods.rawValue & ~(shift | GHOSTTY_MODS_SHIFT_RIGHT.rawValue))
    }

    func mousePos(x: Double, y: Double, mods: ghostty_input_mods_e) {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen() else { return }
        syncGeometry(s)
        let mods = linkMods(s, mods)
        // Ghostty ignores motion at the previous pixel, including changed
        // modifiers. A stationary wheel must use this event's modifiers even
        // if a key-up was lost. Never synthesize a trip outside mid-drag.
        if pointerMods != mods && !buttonDown {
            ghostty_surface_mouse_pos(s, -1, -1, mods)
        }
        pointerMods = mods
        ghostty_surface_mouse_pos(s, x, y, mods)
    }

    func mouseScroll(x: Double, y: Double, mods: ghostty_input_scroll_mods_t) {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen() else { return }
        ghostty_surface_mouse_scroll(s, x, y, mods)
    }

    func hasSelection() -> Bool {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen() else { return false }
        return ghostty_surface_has_selection(s)
    }

    // Cursor point for anchoring the IME composition window: surface points,
    // top-left origin (points, not pixels — ghostty divides out content scale).
    func imePoint() -> (x: Double, y: Double, width: Double, height: Double)? {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen() else { return nil }
        var x: Double = 0, y: Double = 0, w: Double = 0, h: Double = 0
        ghostty_surface_ime_point(s, &x, &y, &w, &h)
        return (x, y, w, h)
    }

    // Copy the current selection to the pasteboard; returns the text.
    func copySelection() -> String? {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen(),
              ghostty_surface_has_selection(s) else { return nil }
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(s, &text) else { return nil }
        defer { ghostty_surface_free_text(s, &text) }
        guard let ptr = text.text, text.text_len > 0 else { return nil }
        return String(decoding: Data(bytes: ptr, count: Int(text.text_len)), as: UTF8.self)
    }

    // Read only the visible viewport, on demand for Compact Workspace.
    func workspaceResources() -> Set<String> {
        assert(Thread.isMainThread)
        guard let s = surfaceIfOpen() else { return [] }
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false)
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(s, selection, &text) else { return [] }
        defer { ghostty_surface_free_text(s, &text) }
        guard let ptr = text.text, text.text_len > 0 else { return [] }
        let count = min(Int(text.text_len), 8192)
        let bytes = UnsafeRawBufferPointer(start: ptr.advanced(by: Int(text.text_len) - count), count: count)
        return WorkspaceResources.hints(in: String(decoding: bytes, as: UTF8.self))
    }

    // Must not race feed: drain the feed queue, then free.
    func close() {
        assert(Thread.isMainThread)
        feedQueue.sync {
            if let s = self.surfaceIfOpen() {
                ghostty_surface_free(s)
                self.lock.lock()
                self.surfaceStore = nil
                self.lock.unlock()
            }
        }
    }
}
