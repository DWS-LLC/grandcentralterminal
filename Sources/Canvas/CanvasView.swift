// The infinite canvas: all mouse/keyboard routing, camera, pane lifecycle.

import AppKit
import CGhostty
import Common

final class CanvasView: NSView {
    // MARK: State

    let worldView = NSView(frame: .zero)
    // Panes locked to the screen, every session's, above the camera world.
    let hud = HudLayer(frame: .zero)
    private(set) var camera = Camera()
    // "Focus zoom" (cmd+z): the pane leaves the camera plane and fills
    // the viewport as a SHARP local fullscreen — the ghostty surface
    // reflows to the full size and re-renders vector-crisp (the old
    // camera fit just magnified the raster past 100%, hence the blur).
    // Saved frame + camera restore on toggle; focus move elsewhere exits.
    private var zoomSavedFrame: NSRect?
    private var zoomSavedCam: Camera?
    var zoomSavedPane: PaneID?
    private var colorPanelGroup: GroupID?
    // True while a pane zoom is live: fit math targets the viewport (not
    // the raw window) and empty-space pan/zoom gestures hold still.
    private var isPaneZoomed: Bool { zoomSavedPane != nil }

    // Real world frame: a zoomed pane's `frame` is the local fullscreen, a
    // gliding one's is mid-flight; placement and collision math must see
    // the saved one, or where it lands.
    func worldFrame(_ pane: PaneView) -> NSRect {
        if let to = glide.target(of: pane.id) { return NSRectOverlap.to(to) }
        guard zoomSavedPane == pane.id, let saved = zoomSavedFrame else { return pane.frame }
        return saved
    }
    // Camera-fit viewport: the window minus the status bar strip (when the
    // bar is up the pane must not slide under it) and minus the top fade,
    // so a fit never lands content in the faded band. A top bar covers
    // the fade, so those two share the strip. Screen points.
    private var viewportSize: CGSize {
        var size = window?.frame.size ?? bounds.size
        let fade = topFadeHeight
        guard statusBar?.superview != nil else {
            size.height -= fade
            return size
        }

        let bar = statusBar?.barHeight ?? 0
        switch GCTConfig.current.statusbarPosition {
        case .top: size.height -= max(bar, fade)
        case .bottom: size.height -= bar + fade
        }
        return size
    }

    // Where a camera fit lands `content` (screen points): the viewport
    // above a bottom bar, minus what sits on top of it (a PiP window, HUDs).
    private func fitRect(for content: CGSize) -> CGRect {
        freeRect(in: fitViewport, for: content, kind: .camera)
    }

    // A camera move keeps clear of what covers the view; a pane zoom fills
    // a rect, so it has its own switches (pip-aware-zoom, hud-aware-zoom).
    private enum FitKind {
        case camera
        case zoom
    }

    private func fitObstacles(_ kind: FitKind) -> [CGRect] {
        let cfg = GCTConfig.current
        var out = [CGRect]()
        if cfg.pipAware, kind == .camera || cfg.pipAwareZoom,
           let pip = PictureInPicture.rect(in: self) {
            out.append(pip)
        }
        if kind == .camera ? cfg.hudAware : cfg.hudAwareZoom {
            out += hud.occupied
        }
        return out
    }

    // `area` minus the obstacles, as the one rect `content` fits in best.
    private func freeRect(in area: CGRect, for content: CGSize, kind: FitKind) -> CGRect {
        let obstacles = fitObstacles(kind)
        guard !obstacles.isEmpty else { return area }

        let free = FreeSpace.rect(in: NSRectOverlap.from(area),
                                  avoiding: obstacles.map(NSRectOverlap.from),
                                  for: Extent(w: content.width, h: content.height))
        return NSRectOverlap.to(free)
    }

    // The viewport above a bottom bar, before any PiP is dodged.
    var fitViewport: CGRect {
        let barH = GCTConfig.current.statusbarEnabled
            && GCTConfig.current.statusbarPosition == .bottom
            && statusBar?.superview != nil ? statusBar?.barHeight ?? 0 : 0
        return CGRect(origin: CGPoint(x: 0, y: barH), size: viewportSize)
    }
    // Per-session state (see SessionCanvas). `cur` is the session the code
    // is acting on: the viewed one, or a parked one inside withCanvas.
    var viewedCanvas = SessionCanvas()
    lazy var cur: SessionCanvas = viewedCanvas
    lazy var canvases: [String: SessionCanvas] = [LocalHost: viewedCanvas]
    var panes: [PaneID: PaneView] {
        get { cur.panes }
        _modify { yield &cur.panes }
    }
    var zOrder: [PaneID] {
        get { cur.zOrder }
        _modify { yield &cur.zOrder }
    }
    private(set) var focusedID: PaneID? {
        get { cur.focusedID }
        set {
            let moved = cur.focusedID != newValue
            cur.focusedID = newValue
            guard moved, let id = newValue else { return }

            hub.reportEvent(PaneEvent(id: id, name: PaneEventName.focused))
        }
    }
    private var focusTrail: FocusTrail {
        get { cur.focusTrail }
        _modify { yield &cur.focusTrail }
    }
    // Multi-select: staged pane ids (right-drag, shift+click, cmd+d)
    // that act as a unit for move/close/group WITHOUT being a daemon
    // group. Cleared on empty clicks, close, and explicit clear.
    var selectedIDs: Set<PaneID> {
        get { cur.selectedIDs }
        _modify { yield &cur.selectedIDs }
    }
    // Terminal groups: daemon-owned membership, local background views.
    var groupMetas: [GroupID: GroupMeta] {
        get { cur.groupMetas }
        _modify { yield &cur.groupMetas }
    }
    var groupViews: [GroupID: GroupView] {
        get { cur.groupViews }
        _modify { yield &cur.groupViews }
    }
    // Rubber-band selection of pane ids (world rect at press/drag).
    var selectionBand: (anchor: CGPoint, current: CGPoint)?
    var selectionView: NSView?
    // Right-click on a group background arms a possible group drag;
    // cleared on up (menu) or when the drag confirms.
    var pendingRightGroup: CGPoint?
    // Points per terminal cell, measured from any open surface (all panes
    // share the ghostty app config, so one measurement serves every
    // cols/rows <-> frame conversion). Nil until a surface exists.
    // Internal for keyboard-resize step; refreshCellMetrics keeps it fresh.
    var cellSize: CGSize?
    // A grid-sized pane created on an empty canvas got a provisional frame
    // (nothing to measure yet); corrected once its surface reports metrics.
    private var pendingGridFixup: (cols: Int, rows: Int)?
    // Directional split from a grouped pane joins it via CreatePane.joinGroup
    // (daemon places inside own bounds + admits; groupMeta broadcast
    // updates views). No client-side pending state.
    // Multi-daemon hub: one CanvasConn per host (local unix + TCP remotes).
    // All pane/group ids are canvas-side (hub-mapped); outbound requests
    // route to the owning connection. `conn` stays as a compat shim over
    // the local host until every call site migrates (see HostHub).
    let hub = HostHub()
    var conn: CanvasConn? { hub.conn(forOwner: "local") }
    private(set) var ghosttyApp: GhosttyApp?
    // OSC 7501 program-status records: one store for every pane on every
    // host (canvas-local; the daemon never sees these bytes).
    let programStatus = ProgramStatusStore()
    // Every key binding: the config's, and the scripts' (CanvasKeys).
    let keyEngine = KeyEngine()
    // Which daemon each script's keymap came from, by script token.
    var keyOwners = [String: String]()
    // The command palette entries scripts published, by script.
    let paletteStore = PaletteStore()
    let keyHold = KeyHold()
    var keyHUD: KeyHUD?
    let arrange = ArrangeState()
    // Programmatic pane moves and resizes ease instead of popping.
    let glide = PaneGlide()
    let remoteRetry = RemoteRetry()
    // The session on screen: "local" (this machine's gctd) or the
    // [host.<name>] whose gctd we attached to. Every attached session keeps
    // its connection and panes (`canvases`); only this one is shown.
    var session = LocalHost
    // The camera left behind in each session, restored on return.
    var sessionCameras = [String: Camera]()
    // cmd+shift+N stores the selection, cmd+N brings it back. Slots span
    // sessions; removePane empties them as their windows die.
    private var commandGroups = CommandGroups()
    // Hosts being dialed for an attach, and the one to show once it lands.
    var attaching = Set<String>()
    var showWhenAttached: String?
    // The viewed session's daemon peer hosts: the "New remote pane" rows.
    var sessionPeers: [PeerInfo] {
        get { cur.peers }
        set { cur.peers = newValue }
    }
    // A switch is mid fade-out (more presses wait), and the next welcome
    // fades the new session in. The generation retires stale give-up timers.
    var switchingSession = false
    var sessionFadePending = false
    var sessionFadeGen = 0
    let notifier = Notifier()
    let notices = NoticeState()
    let dimTicker = DimTicker()
    let cableView = CableView()
    let cableMemo = CableMemo()
    lazy var autoNameRefresh = Coalescer { [weak self] in self?.refreshAutoNames() }

    // Drag state machine.
    private enum Drag {
        case none
        case pan(start: CGPoint, offset0: CGPoint)
        case move(id: PaneID, grabDelta: CGPoint, origin: CGPoint)
        case resize(id: PaneID, zone: PaneView.ResizeZone, rect0: NSRect)
        case surfaceClick(id: PaneID, button: ghostty_input_mouse_button_e)
        // Rubber-band: right-drag on empty space stages a multi-select
        // (no grouping until the user asks via keybind or menu).
        case select(anchor: CGPoint)
        // Multi-select move: every selected member at grab-time offsets.
        case multiMove(members: [PaneID], rects0: [PaneID: NSRect],
                       anchor: CGPoint)
        // Whole-group move: id plus the member offsets at grab time.
        case groupMove(id: GroupID, grabDelta: CGPoint,
                       members: [PaneID], rects0: [PaneID: NSRect])
        // Drag-to-create (opt-drag on empty space): the anchor stays put,
        // the free corner snaps; release opens a pane at the drawn rect.
        case create(anchor: CGPoint)
        // A titlebar dot is held down; it fires on release if the pointer
        // is still on it.
        case control(id: PaneID, control: TitleControl)
    }
    private var drag = Drag.none

    // The pointer has it: daemon rects wait for the release.
    func isHeld(_ id: PaneID) -> Bool {
        switch drag {
        case .move(let p, _, _), .resize(let p, _, _):
            return p == id
        case .multiMove(let members, _, _), .groupMove(_, _, let members, _):
            return members.contains(id)
        default:
            return false
        }
    }
    // Who owns the current trackpad scroll gesture, momentum tail
    // included. Decided on the first event of a gesture so inertia
    // follows the fingers' target, not wherever the cursor drifts to.
    private enum ScrollOwner {
        case none, canvas, terminal(PaneID)
    }
    private var scrollOwner = ScrollOwner.none
    // Window snapping: guide overlay + drag-create state. Overlay views
    // are created lazily (first snap event) so startup stays identical.
    private var snapOverlay: SnapOverlay?
    private var snapSizeLabel: SnapSizeLabel?
    // Opt-drag on empty space arms a drag-to-create pane (confirmed as
    // .create once the pointer moves past the click threshold).
    private var pendingCreate: CGPoint?
    // Weak: removeFromSuperview drops the last strong reference, so the
    // property self-clears after dismissal.
    private weak var switcher: SwitcherView?
    private weak var palette: PaletteView?
    // Panes by when you last used them, across every session: the pane browser's order.
    private var paneRecency = Recency<PaneID>()
    // Names the session when it has no panes to say so.
    private var emptyHint: EmptySessionView?
    var firstRunHandled = false
    // Screen-space overlay status bar (nil when disabled in config).
    var statusBar: StatusBarView?
    // [background] shader: screen-space Metal view under the world view.
    private var backgroundShader: BackgroundShaderView?
    private let fill = FadedFillView()

    // IME composition state (NSTextInputClient below). markedText mirrors
    // the input context's preedit; keyTextAccumulator collects text the IME
    // commits while we're inside keyDown (nil when we're not in keyDown).
    private var markedText = NSMutableAttributedString()
    // Surface the preedit is drawn on — tracks the pane across focus moves
    // so preedit cleanup always targets the surface that shows it.
    private var markedHost: SurfaceHost?
    private var keyTextAccumulator: [String]?
    // Timestamp of the last ctrl/cmd event that performKeyEquivalent
    // declined; AppKit re-offers the same event, which we then claim.
    private var lastEquivTime: TimeInterval?
    // Korean IMEs: a lone high surrogate delivered by insertText, waiting
    // for its trail half.
    private var pendingLeadSurrogate: LeadSurrogate?

    // A focused HUD has the keyboard, whatever session is on screen.
    private var focusedHost: SurfaceHost? {
        hud.focusedHost ?? focusedID.flatMap { panes[$0]?.host }
    }

    // Pane under the cursor at the last mouseMoved.
    private var hoverID: PaneID?
    // Pane whose link set the hand cursor (see surfacePointer).
    var linkPane: PaneID?
    // ⌘ keys (left, right): their release disarms links too.
    private static let cmdKeyCodes: Set<UInt16> = [0x37, 0x36]

    // Abandon any in-progress composition: clear marked text and the
    // preedit the surface is rendering. Focus is leaving the pane.
    private func dropComposition() {
        guard markedText.length > 0 else { return }
        markedText.mutableString.setString("")
        if let host = markedHost, let surface = host.surfaceIfOpen() {
            ghostty_surface_preedit(surface, nil, 0)
        }
        markedHost = nil
    }

    // Session switch, leaving: hide the viewed session's views and let its
    // renderers rest (VT keeps flowing, so it still notifies). Its focus
    // is remembered, but no surface keeps the cursor.
    func parkViewed() {
        exitZoomRestore()
        dropComposition()
        // HUDs stay up across the switch; the keyboard goes back to the world.
        blurHud()
        drag = .none
        hoverID = nil
        if linkPane != nil {
            linkPane = nil
            NSCursor.arrow.set()
        }

        let c = viewedCanvas
        for pane in c.panes.values {
            pane.isHidden = true
            pane.host?.setOcclusion(false)
        }
        for view in c.groupViews.values {
            view.isHidden = true
        }
        c.focusedID.flatMap { c.panes[$0] }?.host?.setFocus(false)
    }

    // Session switch, arriving: `canvas` becomes the viewed one and shows.
    func showViewed(_ canvas: SessionCanvas) {
        viewedCanvas = canvas
        cur = canvas

        for pane in canvas.panes.values {
            pane.isHidden = false
            pane.syncSurfaceSize()
        }
        for view in canvas.groupViews.values {
            view.isHidden = false
        }

        refreshGroupViews()
        restackFloating()
        refreshOcclusion()
        refreshDim()
        autoNameRefresh.schedule()
        scheduleRenderZoom()
        refreshEmptyHint()

        guard let id = canvas.focusedID, let pane = canvas.panes[id] else { return }
        paneRecency.touch(id)
        pane.host?.setFocus(true)
        window?.makeFirstResponder(self)

        // Coming back to the app clears it too (see setupNotices).
        guard NSApp.isActive else { return }
        clearNotice(id)
    }

    // MARK: Setup

    func setup() {
        ghosttyApp = GhosttyApp(delegate: self)
        reportStatus()
        loadConfigKeys()
        worldView.wantsLayer = true
        addSubview(worldView)
        worldView.frame = bounds
        worldView.autoresizingMask = [.width, .height]
        hud.viewport = { [weak self] in self?.fitViewport ?? .zero }
        setupMotion()
        hud.floor = { [weak self] in self?.cells.floor ?? CellMetrics.fallback.floor }
        setupHud()
        fill.frame = bounds
        addSubview(fill, positioned: .below, relativeTo: worldView)
        window?.acceptsMouseMovedEvents = true
        setupStatusBar()
        setupNotices()
        setupDim()
        setupCables()

        if !hub.connectLocal(sockPath: CanvasPaths.sockPath, delegate: self) {
            reconnectLocal(after: 0)
        }
        // Window state drives occlusion: miniaturize / un-hide changes
        // which renderers need to run. Camera moves call refresh via
        // applyCamera; creation refreshes in makePaneView.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didMiniaturizeNotification, object: nil,
            queue: .main) { [weak self] _ in self?.refreshOcclusion() }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didDeminiaturizeNotification, object: nil,
            queue: .main) { [weak self] _ in self?.refreshOcclusion() }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didHideNotification, object: nil,
            queue: .main) { [weak self] _ in self?.refreshOcclusion() }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didUnhideNotification, object: nil,
            queue: .main) { [weak self] _ in self?.refreshOcclusion() }
    }

    // Recompute the theme from config + ghostty and apply it everywhere.
    func applyTheme() {
        // Scheme first: it re-resolves ghostty's background read below.
        let scheme: ColorScheme = GCTTheme.isDark() ? .dark : .light
        ghosttyApp?.setColorScheme(scheme)
        for pane in panes.values { pane.host?.setColorScheme(scheme) }

        GCTTheme.refresh(ghostty: ghosttyApp?.colors ?? GhosttyColors())
        let bg = GCTTheme.current.canvasBackground
        // A live shader replaces the color; its alpha stays in play.
        _ = syncBackgroundShader(opacity: bg.alphaComponent)
        syncFill()
        // Border width is theme state: applyChrome relayouts before
        // repainting, then the surface follows the inset terminal frame.
        for pane in panes.values { pane.applyChrome(); pane.syncSurfaceSize() }
        hud.applyTheme(scheme)

        // Group headroom follows the title font (see PaneView.titleBarHeight).
        GroupGeometry.titleClearance = Double(PaneView.titleBarHeight)
        refreshGroupViews()

        statusBar?.applyTheme()
        layoutStatusBar()
    }

    // Bring the background shader in line with config. Compiles only when
    // the file changed, so reload-config picks up edits. A broken shader
    // logs and keeps the last good one, else falls back to the color.
    // True when a shader is drawing.
    private func syncBackgroundShader(opacity: CGFloat) -> Bool {
        let cfg = GCTConfig.current
        guard let path = cfg.backgroundShader else {
            backgroundShader?.removeFromSuperview()
            backgroundShader = nil
            return false
        }

        if backgroundShader == nil, let view = BackgroundShaderView(rect: bounds) {
            view.autoresizingMask = [.width, .height]
            fill.addSubview(view)
            backgroundShader = view
        }
        guard let view = backgroundShader else { return false }

        do {
            try view.load(path: path)
        } catch {
            NSLog("[gct] background shader \(path): \(error)")
        }
        guard view.isReady else {
            view.removeFromSuperview()
            backgroundShader = nil
            return false
        }

        view.opacity = Float(opacity)
        view.preferredFramesPerSecond = cfg.backgroundShaderFPS
        view.renderScale = cfg.backgroundShaderScale
        return true
    }

    // appearance = "system": light/dark follows macOS, so re-resolve on change.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    override var acceptsFirstResponder: Bool { true }

    // Manual routing: the world layer transform means AppKit hit-testing
    // is meaningless for panes; we take every event ourselves. Screen-space
    // overlays (the switcher) still get normal hit-testing.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        // Screen-space overlays get normal hit-testing: the bar first
        // (it sits on its own topmost layer), then the switcher.
        if let bar = statusBar, bar.superview != nil, bar.frame.contains(p) {
            return super.hitTest(point)
        }
        if let switcher, switcher.window != nil,
           switcher.frame.contains(p) {
            return switcher
        }
        // The palette's own controls take their clicks (a row, the field);
        // a click anywhere else reaches the canvas, which closes it.
        if let palette, palette.window != nil,
           palette.frame.contains(p) {
            return super.hitTest(point)
        }
        return self
    }

    // MARK: Status bar

    private func setupStatusBar() {
        guard GCTConfig.current.statusbarEnabled else { return }
        StatusBarLibrary.ensure()
        let bar = StatusBarView()
        // terminal=true rows open in a new GCT pane, never Apple's
        // Terminal: same placement/focus/camera as cmd+t.
        bar.onTerminal = { [weak self] exe, args in
            self?.openCommandInPane(exe, args: args)
        }
        bar.source = self
        statusBar = bar
        addSubview(bar)
        layoutStatusBar()
        bar.applyTheme()
    }

    /// Run an executable+args in a new pane. Falls back to a login shell
    /// when the command line is empty.
    func openCommandInPane(_ exe: String, args: [String]) {
        let cwd = focusedCwd(onPeer: nil)
        let r = newPaneRect(direction: GCTConfig.current.newWindowDirection)
        var cmd = ([exe] + args).map {
            $0.contains(" ") ? "\"\($0)\"" : $0
        }.joined(separator: " ")
        if cmd.trimmingCharacters(in: .whitespaces).isEmpty {
            cmd = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        }
        askPane(CreatePane(
            rect: Rect(x: r.minX, y: r.minY, w: r.width, h: r.height),
            cwd: cwd,
            name: exe.split(separator: "/").last.map(String.init),
            command: cmd,
            allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap(),
            parent: focusedID), owner: session)
    }

    private func layoutStatusBar() {
        guard let bar = statusBar, bar.superview != nil else { return }
        let h = bar.barHeight
        // Window is already constrained to the visible frame, so top of
        // window == below the menubar. No offset math here.
        let y: CGFloat
        switch GCTConfig.current.statusbarPosition {
        case .top: y = bounds.height - h
        case .bottom: y = 0
        }
        bar.frame = NSRect(x: 0, y: y, width: bounds.width, height: h)
        // On top it sits in the strip the canvas fades in: the canvas is its backdrop.
        bar.fadeHeight = GCTConfig.current.statusbarPosition == .top ? topFadeHeight : 0
        bar.refresh()
    }

    // Configured fade, but only while a menubar sits above the window:
    // autohidden, the visible frame reaches the screen top and there is
    // nothing to blend into.
    private var topFadeHeight: CGFloat {
        guard let screen = window?.screen ?? NSScreen.main else { return 0 }
        guard screen.frame.maxY > screen.visibleFrame.maxY else { return 0 }
        return GCTConfig.current.topFade
    }

    // Who paints the canvas color: the window when the edge is hard, the
    // fill view when it fades (the window background can't be masked, so
    // it goes clear). A shader paints itself inside the fill either way.
    private func syncFill() {
        let bg = GCTTheme.current.canvasBackground
        let shaded = backgroundShader != nil
        let fade = topFadeHeight
        let fading = fade > 0

        fill.fadeHeight = fade
        fill.exponential = GCTConfig.current.topFadeExp
        fill.setColor(fading && !shaded ? bg : nil)
        // No window shadow: on a non-opaque window it traces the canvas
        // edge as a dark hairline under the menubar.
        window?.hasShadow = false
        window?.backgroundColor = shaded || fading ? .clear : bg
        // Alpha < 1 needs a non-opaque window or AppKit ignores it.
        window?.isOpaque = !shaded && !fading && bg.alphaComponent >= 1
    }

    override func layout() {
        super.layout()
        syncFill()
        layoutStatusBar()
        hud.relayout()
    }

    // MARK: Window snapping (helpers; drag call sites below)

    // Gap-aware collision resolve: Overlap.resolve with the configured
    // window-gap (world points, 0 = flush). Every placement path goes
    // through here so the minimum padding holds canvas-wide. The same
    // gap rides the wire (MovePane/CreatePane/MoveGroup/SetFloating)
    // so the daemon arbitrates identically.
    private func gapResolve(_ rect: Rect, obstacles: [Rect]) -> Rect {
        Overlap.resolve(rect, obstacles: obstacles, gap: currentGap())
    }

    private func currentGap() -> Double {
        Double(GCTConfig.current.windowGap)
    }

    // Placement policy pushed to every daemon on connect and reload.
    func layoutPolicy() -> LayoutPolicy {
        LayoutPolicy(gap: currentGap(), titleClearance: Double(PaneView.titleBarHeight),
                     cells: measuredCells)
    }

    // Air a snap must leave between facing edges. Panes only block each
    // other when overlap is off; with it on, snaps may land flush.
    private func snapGap() -> CGFloat {
        GCTConfig.current.allowWindowOverlap ? 0 : CGFloat(currentGap())
    }

    // True when `snapped` still clears everything the collision resolve
    // cleared: obstacle padding, and for a group member the grown group
    // bounds. A snap that fails this would be pushed back by the daemon
    // on mouse-up (the pane jumping off its guide), so it's dropped.
    private func snapClears(_ snapped: NSRect, obstacles: [Rect],
                            moving: PaneID?) -> Bool {
        let want = NSRectOverlap.from(snapped)
        let clean = Overlap.resolve(want, obstacles: obstacles,
                                    gap: Double(snapGap()))
        guard abs(clean.x - want.x) < 0.5, abs(clean.y - want.y) < 0.5 else {
            return false
        }
        guard let moving, let gid = groupOf(moving) else { return true }

        return !GroupLayout.grownClash(
            moving: moving, memberOf: gid, candidate: want,
            panes: paneRects(), groups: groupMetas,
            floating: floatingPanes())
    }

    // `r` snapped both axes; when that fails `clears`, keep whichever
    // single axis still clears (the nearer one) instead of dropping the
    // whole snap. nil = neither axis works.
    //   x clears, y doesn't -> slide along the neighbour's edge, x-only
    private func clearingSnap(_ r: SnapEngine.Result, from rect: NSRect,
                              clears: (NSRect) -> Bool) -> SnapEngine.Result? {
        if clears(r.rect) { return r }

        var xOnly = rect
        xOnly.origin.x = r.rect.minX
        var yOnly = rect
        yOnly.origin.y = r.rect.minY
        let xShift = abs(r.rect.minX - rect.minX)
        let yShift = abs(r.rect.minY - rect.minY)

        var options = [(shift: CGFloat, result: SnapEngine.Result)]()
        if xShift > 0, clears(xOnly) {
            options.append((xShift, SnapEngine.Result(
                rect: xOnly, guidesX: r.guidesX, guidesY: [])))
        }
        if yShift > 0, clears(yOnly) {
            options.append((yShift, SnapEngine.Result(
                rect: yOnly, guidesX: [], guidesY: r.guidesY)))
        }
        return options.min { $0.shift < $1.shift }?.result
    }

    // Config snapping-type -> engine anchors.
    private var snapMode: SnapEngine.Mode {
        switch GCTConfig.current.snappingType {
        case .all: return .all
        case .center: return .center
        case .edges: return .edges
        }
    }

    // Snap scope. Three rules, one place:
    // - a pane IN a group (even solo) snaps only to its siblings'
    //   frames: nothing outside the group, not even its own border
    //   (a solo member has no targets and never snaps);
    // - a whole-group drag snaps the BORDER union to ungrouped panes
    //   and foreign GROUP BORDERS (never into another group's members —
    //   those ride inside their own border);
    // - an ungrouped pane snaps to ungrouped sibling frames and foreign
    //   group borders (never into grouped members).
    // Group borders still collide (Overlap) — this only scopes the
    // magnetic targets + guides.

    // Foreign targets for moving `moving`: sibling frames when grouped
    // (empty when solo), else ungrouped frames + foreign group borders.
    private func snapTargetsForPane(moving: PaneID) -> [NSRect] {
        if let own = groupOf(moving) {
            let siblings = groupMetas[own]?.members ?? []
            return siblings.compactMap { m in
                m == moving ? nil : panes[m]?.frame
            }
        }
        return snapTargetsForUngrouped(excluding: Set([moving]))
    }

    // Foreign targets for outsiders (ungrouped panes, drag-to-create):
    // ungrouped frames + every foreign group border.
    private func snapTargetsForUngrouped(excluding: Set<PaneID>) -> [NSRect] {
        var out = [NSRect]()
        let grouped = Set(groupMetas.values.flatMap(\.members))
        for (id, pane) in panes
            where !excluding.contains(id) && !grouped.contains(id) {
            out.append(pane.frame)
        }
        for (_, b) in GroupLayout.bounds(groups: groupMetas, panes: paneRects()) {
            out.append(NSRectOverlap.to(b))
        }
        return out
    }

    // Foreign targets for a whole-group/block drag of `ids`: ungrouped
    // frames (never grouped members) + foreign group borders (never
    // the dragged groups' own).
    private func snapTargetsForBlock(ids: Set<PaneID>) -> [NSRect] {
        var out = [NSRect]()
        let grouped = Set(groupMetas.values.flatMap(\.members))
        for (id, pane) in panes
            where !ids.contains(id) && !grouped.contains(id) {
            out.append(pane.frame)
        }
        for (gid, b) in GroupLayout.bounds(groups: groupMetas, panes: paneRects()) {
            if let gm = groupMetas[gid]?.members,
               gm.contains(where: { ids.contains($0) }) { continue }
            out.append(NSRectOverlap.to(b))
        }
        return out
    }

    // Snap the moving rect against every same-scope pane anchor, then
    // redraw guides. Returns the (maybe shifted) rect. Runs AFTER
    // the collision resolve: snapping is a drag-time nudge, never a pass
    // through other windows, and over-eager snaps that the resolve
    // pushed back drop their guides (the rect no longer sits on them).
    private func snapMovedRect(_ rect: NSRect, moving: PaneID,
                               obstacles: [Rect]) -> NSRect {
        guard GCTConfig.current.snapping else { hideSnapGuides(); return rect }
        let radius = camera.screenToWorldDistance(GCTConfig.current.snapRadius)
        // Grouped (even solo): siblings only — empty means no snap, no
        // guides. Ungrouped: ungrouped frames + group borders. Never
        // into grouped members from outside.
        let others = snapTargetsForPane(moving: moving)
        let r = SnapEngine.snapMove(rect, others: others, radius: radius,
                                    mode: snapMode, gap: snapGap())
        guard let ok = clearingSnap(r, from: rect, clears: {
            snapClears($0, obstacles: obstacles, moving: moving)
        }) else {
            hideSnapGuides()
            return rect
        }
        showSnapGuides(x: ok.guidesX, y: ok.guidesY, near: ok.rect)
        return ok.rect
    }

    // Keybind snap: move the focused pane to its NEAREST snap target,
    // even when snapping is off (ignores the toggle AND the radius —
    // always lands on the closest anchor). Same scope as drags
    // (siblings when grouped, ungrouped frames + foreign borders
    // otherwise). Runs through the gap resolve after so the landing
    // keeps window-gap air instead of sitting flush, then persists.
    func snapFocusedToNearest() {
        guard let id = focusedID, let pane = panes[id] else { return }
        let others = snapTargetsForPane(moving: id)
        guard !others.isEmpty else { return }
        let r = SnapEngine.snapMove(worldFrame(pane), others: others,
                                    radius: .greatestFiniteMagnitude,
                                    mode: snapMode, gap: snapGap())
        guard r.rect != worldFrame(pane) else { return }
        let clean = NSRectOverlap.to(gapResolve(
            NSRectOverlap.from(r.rect),
            obstacles: GroupLayout.moveObstacles(
                moving: id, memberOf: groupOf(id).map { Set([$0]) } ?? [],
                panes: paneRects(), groups: groupMetas,
                allowOverlap: GCTConfig.current.allowWindowOverlap,
                floating: floatingPanes())))
        // Gap resolve can push off the snapped line; guides only stay
        // when the landing is still on it.
        keepSnapGuides(x: r.guidesX, y: r.guidesY, on: clean)
        glidePanes([PaneRect(id: id, rect: NSRectOverlap.from(clean))])
        hub.movePane(MovePane(id: id, rect: pane.meta.rect,
                        allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()))
    }
    // Whole-group/block drag: snap the BORDER UNION (post-resolve
    // member frames -> padded bounds, mirroring GroupGeometry) to
    // ungrouped frames + foreign group borders. Members ride the
    // border delta rigidly. Guides sit on the border's snapped edges.
    // Callers resolve first, then pass the post-resolve frames here.
    private func snapBlockDelta(members: [PaneID: NSRect],
                                ids: Set<PaneID>, obstacles: [Rect],
                                gap: CGFloat) -> CGPoint {
        guard GCTConfig.current.snapping else { hideSnapGuides(); return .zero }
        guard let union = groupBoundsFrom(members) else { return .zero }
        let radius = camera.screenToWorldDistance(GCTConfig.current.snapRadius)
        // Never into another group's members: ungrouped frames +
        // foreign borders only.
        let others = snapTargetsForBlock(ids: ids)
        let r = SnapEngine.snapMove(union, others: others, radius: radius,
                                    mode: snapMode, gap: gap)
        guard let ok = clearingSnap(r, from: union, clears: {
            snapClears($0, obstacles: obstacles, moving: nil)
        }) else {
            hideSnapGuides()
            return .zero
        }
        showSnapGuides(x: ok.guidesX, y: ok.guidesY, near: ok.rect)
        return CGPoint(x: ok.rect.minX - union.minX, y: ok.rect.minY - union.minY)
    }

    // Resize-side snap: only the zone's moving edges pull. Runs BEFORE
    // the collision clamp so growing into a snapped neighbor still holds
    // at the shared edge instead of punching through.
    private func snapResizedRect(_ rect: NSRect, rect0: NSRect,
                                 zone: PaneView.ResizeZone,
                                 moving: PaneID) -> (rect: NSRect,
                                                     guidesX: [CGFloat],
                                                     guidesY: [CGFloat]) {
        guard GCTConfig.current.snapping else { hideSnapGuides(); return (rect, [], []) }
        let radius = camera.screenToWorldDistance(GCTConfig.current.snapRadius)
        // Same scope as moves: siblings when grouped (empty when solo:
        // no snap, no guides), else ungrouped frames + foreign borders.
        let others = snapTargetsForPane(moving: moving)
        let r = SnapEngine.snapResize(
            rect, west: zone.resizesW, east: zone.resizesE,
            south: zone.resizesS, north: zone.resizesN,
            others: others, radius: radius,
            minSize: minPaneSize, mode: snapMode)
        showSnapGuides(x: r.guidesX, y: r.guidesY, near: r.rect)
        return (r.rect, r.guidesX, r.guidesY)
    }

    // Guide lines that survive the collision resolve stay lit; others
    // (an over-eager snap the blocker pushed back) drop.
    private func keepSnapGuides(x: [CGFloat], y: [CGFloat], on rect: NSRect) {
        let kx = x.filter { gx in
            [rect.minX, rect.midX, rect.maxX].contains { abs($0 - gx) <= 0.5 }
        }
        let ky = y.filter { gy in
            [rect.minY, rect.midY, rect.maxY].contains { abs($0 - gy) <= 0.5 }
        }
        if kx.isEmpty, ky.isEmpty { hideSnapGuides() } else { showSnapGuides(x: kx, y: ky, near: rect) }
    }

    // Paint world-space guides, or clear when nothing aligned. Color
    // from snap-guide-color ("none"/show-snap-guides=false = no paint,
    // only the snap still applies). "default" is the ghostty foreground,
    // translucent.
    // Span covers every pane + the rect.
    private func showSnapGuides(x: [CGFloat], y: [CGFloat], near rect: NSRect) {
        guard !x.isEmpty || !y.isEmpty else { hideSnapGuides(); return }
        guard GCTConfig.current.showSnapGuides else { return }
        guard let color = GCTTheme.current.snapGuide else { return }
        showSnapGuidesRaw(x: x, y: y, near: rect, color: color)
    }

    private func showSnapGuidesRaw(x: [CGFloat], y: [CGFloat], near rect: NSRect,
                                   color: NSColor) {
        if snapOverlay == nil { snapOverlay = SnapOverlay(host: worldView) }
        var span = rect
        for pane in panes.values { span = span.union(pane.frame) }
        let m: CGFloat = 4000
        span = span.insetBy(dx: -m, dy: -m)
        snapOverlay?.show(x: x, y: y, span: span,
                          color: color, scale: camera.scale)
    }

    private func hideSnapGuides() { snapOverlay?.hide() }

    // cols×rows under the pointer for the drag-create rect. Mirrors
    // frameForGrid (titlebar + border included) so the pill reads the
    // terminal size the pane will actually open at.
    private func gridSizeText(for rect: NSRect) -> String {
        guard let cell = cellSize, cell.width > 0, cell.height > 0 else {
            return "\(Int(rect.width))×\(Int(rect.height))pt"
        }
        let bw = GCTTheme.current.borderWidth
        let cols = max(1, Int(round((rect.width - bw * 2) / cell.width)))
        let rows = max(1, Int(round(
            (rect.height - PaneView.titleBarHeight - bw) / cell.height)))
        return "\(cols)×\(rows)"
    }
    // Session-only flip (never moves panes). Guides clear when turning
    // off mid-drag; turning on just arms future drags.
    func toggleSnapping() {
        GCTConfig.current.snapping.toggle()
        if !GCTConfig.current.snapping { hideSnapGuides() }
    }

    // Re-read config.toml and apply live: theme/chrome, keybinds (next
    // keyDown reads the new table), snapping/overlap policy (read per
    // gesture, nothing re-laid-out), the status bar (rebuild when the
    // enabled flag flips, else re-theme), and the doom hotkey toggle.
    // Doom structural keys (enabled, start-hidden, launch-at-login) and
    // the window's collection behavior still need a relaunch.
    func reloadConfig() {
        let oldDoomToggle = GCTConfig.current.doom.toggle
        let oldRemotes = GCTConfig.current.remotes
        let oldGap = GCTConfig.current.windowGap
        let oldOverlap = GCTConfig.current.allowWindowOverlap
        GCTConfig.current = GCTConfig.load()
        loadConfigKeys()
        ghosttyApp?.reloadConfig()
        applyTheme()
        syncStatusBarToConfig()
        for owner in hub.owners() {
            hub.setLayoutPolicy(layoutPolicy(), owner: owner)
        }
        // Gap raised (or overlap flipped off): existing panes keep
        // their flush frames until something moves. Spread them to
        // the new padding once, same as the load-time untangle.
        // Skipped while overlap is allowed: that layout is deliberate.
        if !GCTConfig.current.allowWindowOverlap
            && (GCTConfig.current.windowGap > oldGap || oldOverlap) {
            untangleLoadedPanes()
        }
        // Remote hosts changed: reconnect (new hosts join, removed ones
        // clear, dropped ones retry). Unchanged: still retry dead ones.
        if GCTConfig.current.remotes != oldRemotes {
            // Edited endpoint/token: drop the stale conn so it redials.
            for h in GCTConfig.current.remotes {
                let edited = oldRemotes.contains {
                    $0.name == h.name
                        && ($0.ticket != h.ticket || $0.ssh != h.ssh
                            || $0.token != h.token)
                }
                guard edited else { continue }
                removeOwnerPanes(owner: h.name)
                hub.disconnect(owner: h.name)
            }
            syncRemotes()
        } else {
            for h in GCTConfig.current.remotes where hub.conn(forOwner: h.name) == nil {
                syncRemotes()
                break
            }
        }
        for pane in panes.values { pane.applyChrome() }
        if GCTConfig.current.doom.toggle?.key != oldDoomToggle?.key ||
            GCTConfig.current.doom.toggle?.mods != oldDoomToggle?.mods {
            NotificationCenter.default.post(name: .gctDoomHotkeyChanged, object: nil)
        }
        warnDoomNeedsRelaunch()
        NSLog("[gct] config reloaded from \(GCTConfig.path)")
    }

    // The window's non-activating style is fixed at launch (doom mode
    // only). A reload that flips [doom] enabled leaves it stale, so say
    // so instead of silently half-applying.
    private var doomWarnedFor: Bool?

    private func warnDoomNeedsRelaunch() {
        guard let window else { return }
        let launchedDoom = window.styleMask.contains(.nonactivatingPanel)
        let enabled = GCTConfig.current.doom.enabled
        if enabled == launchedDoom { doomWarnedFor = nil }
        guard enabled != launchedDoom, doomWarnedFor != enabled else { return }

        doomWarnedFor = enabled

        let alert = NSAlert()
        alert.messageText = "Relaunch to apply doom mode"
        alert.informativeText = "[doom] enabled changed. It only takes effect on launch."
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    // Match the status bar's existence to the (possibly reloaded) flag:
    // enabling builds it, disabling tears it down, otherwise re-theme.
    private func syncStatusBarToConfig() {
        if GCTConfig.current.statusbarEnabled, statusBar == nil {
            setupStatusBar()
        } else if !GCTConfig.current.statusbarEnabled, let bar = statusBar {
            bar.tearDown()
            bar.removeFromSuperview()
            statusBar = nil
        } else {
            statusBar?.reload()
            layoutStatusBar()
        }
    }

    private var isIdleDrag: Bool {
        if case .none = drag { return true }
        return false
    }
    // Drag-to-create band: reuse the blue selection styling, but draw
    // the SNAPPED rect so the box matches the pane that will open. The
    // size pill reads cols×rows from the same box.
    private func showCreateBand(at world: CGPoint) {
        guard case .create(let anchor) = drag else { return }
        let drawn = snappedCreateRect(anchor: anchor, free: world)
        selectionBand = (anchor: CGPoint(x: drawn.rect.minX, y: drawn.rect.minY),
                         current: CGPoint(x: drawn.rect.maxX, y: drawn.rect.maxY))
        showSelectionBand()
        if snapSizeLabel == nil { snapSizeLabel = SnapSizeLabel(host: self) }
        snapSizeLabel?.show(gridSizeText(for: drawn.rect),
                            near: convert(NSEvent.mouseLocation, from: nil),
                            in: self)
        if drawn.guideX == nil, drawn.guideY == nil {
            hideSnapGuides()
        } else {
            showSnapGuides(x: drawn.guideX.map { [$0] } ?? [],
                           y: drawn.guideY.map { [$0] } ?? [],
                           near: drawn.rect)
        }
    }

    // Free corner snapped to nearby edges (when snapping is on); press
    // anchor fixed. Enforces minPaneSize so the pill and the
    // created pane agree.
    private func snappedCreateRect(anchor: CGPoint, free: CGPoint)
        -> (rect: NSRect, guideX: CGFloat?, guideY: CGFloat?) {
        var corner = free
        var gx: CGFloat?; var gy: CGFloat?
        if GCTConfig.current.snapping {
            // A drawn pane opens ungrouped: ungrouped frames + group
            // borders (never into grouped members).
            let others = snapTargetsForUngrouped(excluding: [])
            let s = SnapEngine.snapPoint(
                free, others: others,
                radius: camera.screenToWorldDistance(GCTConfig.current.snapRadius),
                mode: snapMode)
            corner = s.point; gx = s.guideX; gy = s.guideY
        }
        var rect = NSRect(
            x: min(anchor.x, corner.x), y: min(anchor.y, corner.y),
            width: abs(corner.x - anchor.x), height: abs(corner.y - anchor.y))
        let minW = minPaneSize.width, minH = minPaneSize.height
        if rect.width < minW {
            rect.origin.x = corner.x >= anchor.x ? anchor.x : anchor.x - minW
            rect.size.width = minW
            if corner.x >= anchor.x, gx != nil,
               abs(anchor.x + minW - gx!) > 0.5 { gx = nil }
            if corner.x < anchor.x, gx != nil,
               abs(anchor.x - minW - gx!) > 0.5 { gx = nil }
        }
        if rect.height < minH {
            rect.origin.y = corner.y >= anchor.y ? anchor.y : anchor.y - minH
            rect.size.height = minH
            if corner.y >= anchor.y, gy != nil,
               abs(anchor.y + minH - gy!) > 0.5 { gy = nil }
            if corner.y < anchor.y, gy != nil,
               abs(anchor.y - minH - gy!) > 0.5 { gy = nil }
        }
        return (rect, gx, gy)
    }

    private func applyCamera() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        worldView.layer?.sublayerTransform = camera.transform()
        CATransaction.commit()
        refreshOcclusion()
        scheduleRenderZoom()
    }

    // Vector zoom: the camera transform scales the already-rendered
    // raster (cheap, soft), so once the camera rests, each visible pane
    // re-renders at the true scale and the residual blur goes away.
    // Debounced: gestures and glides keep the cheap path.
    //
    //   gesture ──▶ transform only ──(settle)──▶ surface rebuilt at scale
    private var renderZoomWork: DispatchWorkItem?
    private static let renderZoomSettle: TimeInterval = 0.25

    private func scheduleRenderZoom() {
        renderZoomWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.applyRenderZoom()
        }
        renderZoomWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.renderZoomSettle, execute: work)
    }

    private func applyRenderZoom() {
        for pane in panes.values {
            let origin = camera.worldToScreen(worldFrame(pane).origin)
            let size = worldFrame(pane).size
                .applying(CGAffineTransform(scaleX: camera.scale, y: camera.scale))
            guard bounds.intersects(NSRect(origin: origin, size: size)) else { continue }

            pane.syncRenderZoom(camera: camera.scale)
            pane.syncTitleZoom(camera: camera.scale)
        }

        // Group titles are text layers too; same settle, same frustum.
        for group in groupViews.values where !group.isHidden {
            let origin = camera.worldToScreen(group.frame.origin)
            let size = group.frame.size
                .applying(CGAffineTransform(scaleX: camera.scale, y: camera.scale))
            guard bounds.intersects(NSRect(origin: origin, size: size)) else { continue }

            group.syncTitleZoom(camera: camera.scale)
        }
    }

    // Renderer pause per pane: ghostty stops a surface's DisplayLink
    // while occluded (VT keeps flowing, presents stop). Sources:
    // camera frustum (off-screen panes), miniaturized/hidden window.
    // Cheap rect test, idempotent inside ghostty (visible==visible
    // short-circuits). Called on every camera commit + window state
    // change; panes created visible by default (makePaneView refreshes).
    func refreshOcclusion() {
        assert(Thread.isMainThread)
        // Ordered-out (doom-hidden) or miniaturized: no surface can
        // present, so pause every DisplayLink. VT keeps flowing; the
        // ring replays on show. Without this, doom-hidden burns GPU on
        // a window nobody can see.
        let windowVisible = (window?.isVisible ?? false) && !(window?.isMiniaturized ?? false)
        let viewBounds = bounds
        backgroundShader?.isPaused = !windowVisible
        hud.refreshOcclusion(windowVisible: windowVisible)
        // A parked session stays occluded; only the viewed one is tested.
        for pane in viewedCanvas.panes.values {
            guard let host = pane.host else { continue }
            // World frame -> screen: camera transform, then view bounds.
            let sp = camera.worldToScreen(pane.frame.origin)
            let ss = pane.frame.size.applying(
                CGAffineTransform(scaleX: camera.scale, y: camera.scale))
            let screenRect = NSRect(origin: sp, size: ss)
            // The zoomed pane fills the viewport by construction: never
            // let a stale frustum test pause its renderer mid-zoom.
            let visible = windowVisible
                && (pane.id == zoomSavedPane || viewBounds.intersects(screenRect))
            host.setOcclusion(visible)
        }
    }

    private func viewPoint(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    private func worldPoint(_ event: NSEvent) -> CGPoint {
        camera.screenToWorld(viewPoint(event))
    }

    // MARK: Pane lookup helpers

    private func topPane(at worldPoint: CGPoint, grab: CGFloat = 0) -> PaneView? {
        for id in zOrder.reversed() {
            if let pane = panes[id], pane.containsWorld(worldPoint, grab: grab) { return pane }
        }
        return nil
    }

    private func bringToFront(_ id: PaneID) {
        guard let pane = panes[id] else { return }
        zOrder.removeAll { $0 == id }
        zOrder.append(id)
        pane.removeFromSuperview()
        worldView.addSubview(pane)
        restackFloating()
    }

    // Live floating ids from pane metas.
    func floatingPanes() -> Set<PaneID> {
        Set(panes.values.lazy.filter(\.meta.floating).map(\.id))
    }

    // Floating panes stack above every tiled pane (order within each
    // layer follows zOrder). The zoomed pane sits above everything —
    // including floaters — while zoomed. Called after focus/z changes
    // and meta updates.
    func restackFloating() {
        for id in zOrder {
            guard let pane = panes[id], !pane.meta.floating else { continue }
            pane.removeFromSuperview()
            worldView.addSubview(pane)
        }
        for id in zOrder {
            guard let pane = panes[id], pane.meta.floating else { continue }
            pane.removeFromSuperview()
            worldView.addSubview(pane)
        }
        if let z = zoomSavedPane, let pane = panes[z] {
            pane.removeFromSuperview()
            worldView.addSubview(pane)
        }
    }

    // Toggle float on the focused pane. Daemon owns the flag (persisted
    // + broadcast via paneMeta); restack locally for instant feedback.
    func toggleFloating() {
        // A focused HUD is already as floating as it gets: float lets it go.
        if hud.focusedID != nil {
            toggleHud()
            return
        }
        guard let id = focusedID, let pane = panes[id] else { return }
        let next = !pane.meta.floating
        var meta = pane.meta
        meta.floating = next
        pane.update(meta: meta, frame: .keep)
        restackFloating()
        hub.setFloating(SetFloating(id: id, floating: next,
            allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()))
    }
    func focusPane(_ id: PaneID) {
        focusPane(id, raise: true)
    }

    // raise=false: focus without restacking. Hover focus must not churn
    // z-order on every mouse sweep; click/keyboard focus still raises.
    func focusPane(_ id: PaneID, raise: Bool) {
        guard panes[id] != nil else { return }
        // A parked session only remembers its focus; the surfaces stay
        // unfocused until it is shown, so just one pane ever has the cursor.
        let live = cur === viewedCanvas
        if let old = focusedID, old != id {
            if live { panes[old]?.host?.setFocus(false) }
            panes[old]?.isFocused = false
            if live { dropComposition() }
        }
        focusedID = id
        arrange.noteFocus(id, deliberate: raise && live)
        // Hover focus (raise: false) sweeps past panes you never used.
        if live, raise { paneRecency.touch(id) }
        guard live else {
            panes[id]?.isFocused = true
            if raise { bringToFront(id) }
            return
        }

        blurHud()
        clearNotice(id)
        // An explicit focus move exits a pane zoom: restore the zoomed
        // pane's frame + camera before going somewhere new.
        if zoomSavedPane != nil, zoomSavedPane != id {
            exitZoomRestore()
        }
        if let pane = panes[id] {
            pane.isFocused = true
            pane.host?.setFocus(true)
            if !overlayOpen { window?.makeFirstResponder(self) }
        }
        if raise { bringToFront(id) }
        refreshDim()
    }

    // A HUD takes the keyboard. The viewed session's focused pane keeps its
    // place but lets go of the cursor: one surface has it at a time.
    func focusHud(_ id: PaneID) {
        guard hud.pane(id) != nil, hud.focusedID != id else { return }

        if hud.focusedID == nil,
           let wid = viewedCanvas.focusedID, let world = viewedCanvas.panes[wid] {
            world.isFocused = false
            world.host?.setFocus(false)
        }
        dropComposition()
        hud.focus(id)
        clearNotice(id)
        if !overlayOpen { window?.makeFirstResponder(self) }
        refreshDim()
    }

    // The keyboard goes back to the world pane the HUD took it from.
    func blurHud() {
        guard hud.focusedID != nil else { return }

        dropComposition()
        hud.blur()
        guard let wid = viewedCanvas.focusedID, let world = viewedCanvas.panes[wid] else { return }

        world.isFocused = true
        world.host?.setFocus(true)
    }

    // MARK: Mouse
    // A press that moved focus to another pane; the camera follows on
    // release if it stayed a click (never mid-drag: the camera moving
    // under the cursor would corrupt move/resize/selection math).
    private var pendingClickFocus: (id: PaneID, at: CGPoint)?
    private static let clickSlop: CGFloat = 4

    override func mouseDown(with event: NSEvent) {
        // A click that reaches the canvas is outside the switcher and the palette.
        closeOverlays()
        window?.makeFirstResponder(self)
        pendingClickFocus = nil
        if hud.mouseDown(event, at: viewPoint(event)) == .taken { return }

        // Drags start from where panes really are, not mid-glide.
        glide.finish()
        let world = worldPoint(event)
        // Cables sit under the panes: a pane hit wins, then ties and cables.
        if topPane(at: world, grab: camera.screenToWorldDistance(5)) == nil,
           cableMouseDown(world, clicks: event.clickCount) {
            drag = .none
            return
        }
        if let pane = topPane(at: world, grab: camera.screenToWorldDistance(5)) {
            // A titlebar dot: focus the pane so the action lands on it, then
            // hold the dot until release. Beats the shift and resize paths.
            if let control = pane.control(at: world, camera: camera.scale) {
                focusPane(pane.id)
                pane.setControlPressed(control)
                drag = .control(id: pane.id, control: control)
                return
            }
            // Shift+click on chrome (titlebar/border, NOT the terminal
            // surface) toggles multi-select; terminal-area shift+click
            // keeps extending text selection. Resize zones still resize.
            if event.modifierFlags.contains(.shift) && !pane.surfaceContains(world),
               pane.resizeZone(at: world, screenTolerance: camera.screenToWorldDistance(5)) == nil {
                focusPane(pane.id)
                toggleSelected(pane.id)
                drag = .none
                return
            }
            let hadFocus = focusedID == pane.id
            focusPane(pane.id)
            if !hadFocus { pendingClickFocus = (pane.id, viewPoint(event)) }
            // Plain click on an unselected pane drops the staging (the
            // titlebar drag path above keeps it for block moves).
            if !event.modifierFlags.contains(.shift), !selectedIDs.contains(pane.id) {
                clearSelection()
            }
            if let zone = pane.resizeZone(at: world,
                                          screenTolerance: camera.screenToWorldDistance(5)) {
                // Resize of a zoomed pane: exit zoom first (restore frame
                // + camera), then resize the restored frame.
                if zoomSavedPane == pane.id { exitZoomRestore() }
                guard let pane = panes[pane.id] else { return }
                // Post-restore the cursor may no longer sit in a zone
                // (frame shrank back): fall through to titlebar/surface.
                if let zone = pane.resizeZone(at: world,
                                              screenTolerance: camera.screenToWorldDistance(5)) {
                    drag = .resize(id: pane.id, zone: zone, rect0: pane.frame)
                    return
                }
            }
            let restored = panes[pane.id] ?? pane
            if restored.isInTitlebar(world) {
                // Titlebar grab on a zoomed pane: exit zoom first, then
                // move the restored pane (grab delta recomputed).
                if zoomSavedPane == restored.id { exitZoomRestore() }
                guard let pane = panes[restored.id] else { return }
                // Dragging a selected pane's titlebar moves the whole
                // selection as a rigid block.
                if selectedIDs.contains(pane.id), selectedIDs.count >= 2 {
                    var rects = [PaneID: NSRect]()
                    for m in selectedIDs {
                        if let p = panes[m] { rects[m] = p.frame }
                    }
                    drag = .multiMove(members: Array(rects.keys), rects0: rects,
                                      anchor: world)
                    return
                }
                drag = .move(id: pane.id,
                             grabDelta: CGPoint(x: world.x - pane.frame.minX,
                                                y: world.y - pane.frame.minY),
                             origin: pane.frame.origin)
                return
            }
            let pane = panes[pane.id] ?? pane
            let local = pane.surfacePoint(at: world)
            let mods = GhosttyMods(event.modifierFlags)
            let button: ghostty_input_mouse_button_e =
                switch event.buttonNumber {
                case 1: GHOSTTY_MOUSE_RIGHT
                case 2: GHOSTTY_MOUSE_MIDDLE
                default: GHOSTTY_MOUSE_LEFT
                }
            // ⌘-click: ghostty may have missed the ⌘ press (unfocused pane,
            // inactive app), so re-arm the link before pressing.
            if event.modifierFlags.contains(.command) {
                relink(pane, at: world, event.modifierFlags)
            } else {
                pane.host?.mousePos(x: local.x, y: local.y, mods: mods)
            }
            pane.host?.mouseButton(GHOSTTY_MOUSE_PRESS, button, mods)
            drag = .surfaceClick(id: pane.id, button: button)
            return
        }

        // Group background (not on a pane): drag moves the whole group —
        // even with opt held (opt-drag creates panes only on EMPTY space).
        if let g = topGroup(at: world), let b = groupBounds(g.id) {
            var rects = [PaneID: NSRect]()
            for m in groupMetas[g.id]?.members ?? [] {
                if let p = panes[m] { rects[m] = p.frame }
            }
            drag = .groupMove(id: g.id,
                              grabDelta: CGPoint(x: world.x - b.minX,
                                                 y: world.y - b.minY),
                              members: Array(rects.keys), rects0: rects)
            return
        }

        // Opt-drag on empty space draws a new pane (snapped free corner,
        // live cols×rows pill); plain drag pans. Armed here, confirmed
        // as .create once the pointer moves past the click threshold.
        if event.modifierFlags.contains(.option) {
            pendingCreate = world
            if !event.modifierFlags.contains(.shift) { clearSelection() }
            return
        }
        // Pane zoom holds the camera: empty-space drags do nothing (the
        // pane fills the viewport; panning would just lose it). Toggle or
        // focus-move to exit.
        if !event.modifierFlags.contains(.shift) { clearSelection() }
        if !isPaneZoomed {
            drag = .pan(start: viewPoint(event), offset0: camera.offset)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if hud.mouseDragged(event, at: viewPoint(event)) == .taken { return }
        if cableMouseDragged(worldPoint(event)) { return }
        // Opt-drag armed on empty space: past the click threshold it
        // becomes a drag-to-create (world-space rect + size pill).
        if let anchor = pendingCreate, isIdleDrag {
            let world = worldPoint(event)
            let tol = camera.screenToWorldDistance(6)
            if abs(world.x - anchor.x) > tol || abs(world.y - anchor.y) > tol {
                drag = .create(anchor: anchor)
                selectionBand = (anchor: anchor, current: world)
                showCreateBand(at: world)
            }
            return
        }
        switch drag {
        case .pan(let start, let offset0):
            let p = viewPoint(event)
            camera.offset = CGPoint(x: offset0.x + (p.x - start.x),
                                    y: offset0.y + (p.y - start.y))
            applyCamera()
        case .select(let anchor):
            selectionBand = (anchor: anchor, current: worldPoint(event))
            showSelectionBand()
        case .create:
            showCreateBand(at: worldPoint(event))
        case .control(let id, let control):
            // Held dot: lit while the pointer is on it, released when it slides off.
            guard let pane = panes[id] else { return }
            let over = pane.control(at: worldPoint(event), camera: camera.scale) == control
            pane.setControlPressed(over ? control : nil)
        case .groupMove(let id, let grabDelta, let members, let rects0):
            let world = worldPoint(event)
            guard let b0 = groupBoundsFrom(rects0) else { return }
            let want = CGPoint(x: world.x - grabDelta.x, y: world.y - grabDelta.y)
            let dx = want.x - b0.minX, dy = want.y - b0.minY
            // Member targets from grab-time layout (no drift).
            var targets = [PaneID: Rect]()
            for m in members {
                guard let r0 = rects0[m] else { continue }
                targets[m] = Rect(x: Double(r0.minX + dx),
                                  y: Double(r0.minY + dy),
                                  w: Double(r0.width), h: Double(r0.height))
            }
            guard !targets.isEmpty else { return }
            let rects = paneRects()
            var varied = rects
            for (m, t) in targets { varied[m] = t }
            guard let grown = GroupLayout.bounds(
                groups: groupMetas, panes: varied)[id] else { return }
            let foreign = GroupLayout.blockObstacles(
                moving: id, panes: varied, groups: groupMetas,
                floating: floatingPanes())
            if foreign.contains(where: { Overlap.overlaps(grown, $0) }) {
                // Static world by default: SLIDE the block along the
                // collision (nothing else moves). Opt-in
                // (allow-mouse-drag-to-push): foreigners yield instead.
                if !GCTConfig.current.allowMouseDragToPush {
                    let clean = gapResolve(
                        NSRectOverlap.from(NSRect(
                            x: b0.minX + dx, y: b0.minY + dy,
                            width: b0.width, height: b0.height)),
                        obstacles: foreign)
                    // Snap AFTER the slide resolve (shove path below
                    // returns early, unsnapped): post-resolve member
                    // frames, so the snap and guides sit on pane
                    // edges, not the padded union.
                    var slid = [PaneID: NSRect]()
                    let sdx0 = clean.x - Double(b0.minX),
                        sdy0 = clean.y - Double(b0.minY)
                    for m in members {
                        guard let r0 = rects0[m] else { continue }
                        slid[m] = NSRect(x: r0.minX + sdx0, y: r0.minY + sdy0,
                                         width: r0.width, height: r0.height)
                    }
                    let s = snapBlockDelta(members: slid, ids: Set(members), obstacles: foreign,
                                            gap: snapGap())
                    for m in members {
                        guard let pane = panes[m], let r0 = rects0[m] else { continue }
                        pane.setRect(NSRect(x: r0.minX + sdx0 + Double(s.x),
                                            y: r0.minY + sdy0 + Double(s.y),
                                            width: r0.width, height: r0.height),
                                     notifySurface: false)
                    }
                    refreshGroupViews()
                    refreshOcclusion()
                    return
                }
                let (axis, sign): (Overlap.Axis, Int)
                if abs(dx) >= abs(dy), dx != 0 {
                    axis = .horizontal; sign = dx > 0 ? 1 : -1
                } else if dy != 0 {
                    axis = .vertical; sign = dy > 0 ? 1 : -1
                } else {
                    return // no motion: hold
                }
                let moves = GroupLayout.shoveAside(
                    grown: grown, moving: members[0], memberOf: Set([id]),
                    panes: varied, groups: groupMetas,
                    axis: axis, sign: sign,
                    allowOverlap: GCTConfig.current.allowWindowOverlap,
                    floating: floatingPanes(), gap: currentGap())
                var check = varied
                for (pid, r) in moves { check[pid] = r }
                guard shoveClearsBlock(grown: grown, id: id,
                                        panes: check) else { return }
                for (pid, r) in moves {
                    guard let pane = panes[pid], NSRectOverlap.to(r) != worldFrame(pane) else { continue }
                    // Shoved, not held: it glides out of the way.
                    glidePanes([PaneRect(id: pid, rect: r)])
                    hub.movePane(MovePane(
                        id: pid, rect: r,
                        allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()))
                }
            }
            // Free path: no obstacle contact. Snap MEMBER frames (not
            // the padded union), ride rigid. refreshGroupViews rides
            // along so the group background tracks the members live.
            var free = [PaneID: NSRect]()
            for m in members {
                guard let r0 = rects0[m] else { continue }
                free[m] = NSRect(x: r0.minX + dx, y: r0.minY + dy,
                                 width: r0.width, height: r0.height)
            }
            let s = snapBlockDelta(members: free, ids: Set(members),
                                   obstacles: foreign, gap: snapGap())
            for m in members {
                guard let pane = panes[m], let r0 = rects0[m] else { continue }
                pane.setRect(NSRect(x: r0.minX + dx + s.x, y: r0.minY + dy + s.y,
                                    width: r0.width, height: r0.height),
                             notifySurface: false)
            }
            refreshGroupViews()
            refreshOcclusion()
        case .multiMove(let members, let rects0, let anchor):
            let world = worldPoint(event)
            let dx = world.x - anchor.x, dy = world.y - anchor.y
            // Rigid block: shift grab-time frames by the cursor delta,
            // drop panes that no longer exist. The whole SELECTION
            // resolves as one union rect against foreign obstacles (same
            // static-world rule as group drags: slide, never shove), so
            // relative offsets survive and the block never shears.
            var targets = [PaneID: NSRect]()
            for m in members {
                guard let r0 = rects0[m], panes[m] != nil else { continue }
                targets[m] = NSRect(x: r0.minX + dx, y: r0.minY + dy,
                                    width: r0.width, height: r0.height)
            }
            guard !targets.isEmpty,
                  let union1 = groupBoundsFrom(targets) else { return }
            let rects = paneRects()
            let floating = floatingPanes()
            var foreign = [Rect]()
            for (id, r) in rects where targets[id] == nil && !floating.contains(id) {
                foreign.append(r)
            }
            for (_, b) in GroupLayout.bounds(groups: groupMetas, panes: rects) {
                foreign.append(b)
            }
            let clean = gapResolve(NSRectOverlap.from(union1), obstacles: foreign)
            // Snap AFTER the resolve: post-resolve member frames (not
            // the union), members ride the final delta rigidly.
            // Same-group-only selection snaps in-group (siblings); a
            // mixed/groupless selection uses block scope (ungrouped
            // frames + foreign borders). snapBlockDelta repaints guides.
            var slidTargets = [PaneID: NSRect]()
            let cdx = clean.x - Double(union1.minX),
                cdy = clean.y - Double(union1.minY)
            for (m, want) in targets {
                slidTargets[m] = NSRect(x: want.minX + cdx, y: want.minY + cdy,
                                        width: want.width, height: want.height)
            }
            let selIDs = Set(targets.keys)
            let selGroups = Set(selIDs.compactMap { groupOf($0) })
            // Snap clearance: `foreign` minus the selection's own group
            // borders (the selected members live inside those). Same air
            // as single-pane snaps: none when overlap is allowed.
            let selGap = snapGap()
            var snapObstacles = [Rect]()
            for (id, r) in rects where targets[id] == nil && !floating.contains(id) {
                snapObstacles.append(r)
            }
            for (gid, b) in GroupLayout.bounds(groups: groupMetas, panes: rects)
                where !selGroups.contains(gid) {
                snapObstacles.append(b)
            }
            let s: CGPoint
            if selGroups.count == 1, let only = selGroups.first,
               selIDs.isSubset(of: Set(groupMetas[only]?.members ?? [])) {
                // In-group: snap frames to non-selected siblings.
                // Sibling frames come from the post-resolve layout
                // (slidTargets when selected, live frames otherwise) —
                // stale pre-drag frames would offset every guide.
                let siblings = (groupMetas[only]?.members ?? []).compactMap { m -> NSRect? in
                    guard !selIDs.contains(m) else { return nil }
                    return slidTargets[m] ?? panes[m]?.frame
                }
                var sdx2: CGFloat = 0, sdy2: CGFloat = 0
                let inRadius = camera.screenToWorldDistance(GCTConfig.current.snapRadius)
                for m in slidTargets.values {
                    let r = SnapEngine.snapMove(m, others: siblings,
                                                radius: inRadius, mode: snapMode,
                                                gap: selGap)
                    let dx = r.rect.minX - m.minX, dy = r.rect.minY - m.minY
                    if dx != 0, (sdx2 == 0 || abs(dx) < abs(sdx2)) { sdx2 = dx }
                    if dy != 0, (sdy2 == 0 || abs(dy) < abs(sdy2)) { sdy2 = dy }
                }
                // Each member must still clear the padding + non-selected
                // frames after the shift, else the snap is dropped.
                // Per axis: a failing y shift keeps the clean x one.
                func shiftClears(_ dx: CGFloat, _ dy: CGFloat) -> Bool {
                    slidTargets.values.allSatisfy { m in
                        snapClears(m.offsetBy(dx: dx, dy: dy),
                                   obstacles: snapObstacles, moving: nil)
                    }
                }
                if !shiftClears(sdx2, sdy2) {
                    let xOK = sdx2 != 0 && shiftClears(sdx2, 0)
                    let yOK = sdy2 != 0 && shiftClears(0, sdy2)
                    if xOK && yOK {
                        // Keep the nearer axis, as the combined test failed.
                        if abs(sdx2) <= abs(sdy2) { sdy2 = 0 } else { sdx2 = 0 }
                    } else if xOK {
                        sdy2 = 0
                    } else if yOK {
                        sdx2 = 0
                    } else {
                        sdx2 = 0; sdy2 = 0
                    }
                }
                var snapped = union1
                snapped.origin.x += cdx + Double(sdx2)
                snapped.origin.y += cdy + Double(sdy2)
                var gx = [CGFloat](), gy = [CGFloat]()
                for m in slidTargets.values {
                    let sx = m.minX + sdx2, mx = m.midX + sdx2, xx = m.maxX + sdx2
                    let sy = m.minY + sdy2, my = m.midY + sdy2, yy = m.maxY + sdy2
                    for o in siblings {
                        for (a, t) in [(sx, o.minX), (sx, o.maxX + selGap), (xx, o.minX - selGap), (xx, o.maxX)]
                            where snapMode != .center && abs(a - t) <= 0.5 && !gx.contains(a) { gx.append(a) }
                        if snapMode != .edges, abs(mx - o.midX) <= 0.5, !gx.contains(o.midX) { gx.append(o.midX) }
                        for (a, t) in [(sy, o.minY), (sy, o.maxY + selGap), (yy, o.minY - selGap), (yy, o.maxY)]
                            where snapMode != .center && abs(a - t) <= 0.5 && !gy.contains(a) { gy.append(a) }
                        if snapMode != .edges, abs(my - o.midY) <= 0.5, !gy.contains(o.midY) { gy.append(o.midY) }
                    }
                }
                showSnapGuides(x: gx, y: gy, near: snapped)
                s = CGPoint(x: sdx2, y: sdy2)
            } else {
                s = snapBlockDelta(members: slidTargets, ids: selIDs,
                                   obstacles: snapObstacles, gap: selGap)
            }
            let sdx = cdx + Double(s.x)
            let sdy = cdy + Double(s.y)
            for (m, want) in targets {
                guard let pane = panes[m] else { continue }
                pane.setRect(NSRect(x: want.minX + sdx, y: want.minY + sdy,
                                    width: want.width, height: want.height),
                             notifySurface: false)
            }
            refreshGroupViews()
            refreshOcclusion()
        case .move(let id, let grabDelta, _):
            guard let pane = panes[id] else { return }
            let world = worldPoint(event)
            var rect = NSRect(x: world.x - grabDelta.x, y: world.y - grabDelta.y,
                              width: pane.frame.width,
                              height: pane.frame.height)
            let memberOf: Set<GroupID> = groupOf(id).map { Set([$0]) } ?? []
            let obstacles = GroupLayout.moveObstacles(
                moving: id, memberOf: memberOf, panes: paneRects(),
                groups: groupMetas,
                allowOverlap: GCTConfig.current.allowWindowOverlap,
                floating: floatingPanes())
            // Fast path preserves old behavior exactly: no groups, overlap
            // allowed = untouched.
            if !obstacles.isEmpty || !GCTConfig.current.allowWindowOverlap {
                rect = NSRectOverlap.to(gapResolve(
                    NSRectOverlap.from(rect), obstacles: obstacles))
            }
            // Members: static world by default — slide along collisions
            // (frames via the resolve above, grown bounds via the slide
            // below), hold only when truly wedged. Opt-in
            // (allow-mouse-drag-to-push): shove foreigners aside instead.
            if let memberOf = groupOf(id) {
                if GCTConfig.current.allowMouseDragToPush {
                    let ok = shoveForeignForMember(
                        id: id, memberOf: memberOf,
                        candidate: NSRectOverlap.from(rect), from: pane.frame)
                    guard ok else { return }
                } else {
                    var candidate = NSRectOverlap.from(rect)
                    let floating = floatingPanes()
                    if GroupLayout.grownClash(
                        moving: id, memberOf: memberOf, candidate: candidate,
                        panes: paneRects(), groups: groupMetas,
                        floating: floating) {
                        candidate = GroupLayout.slideGrownRect(
                            candidate: candidate,
                            moving: id, memberOf: memberOf,
                            panes: paneRects(), groups: groupMetas,
                            floating: floating)
                        guard !GroupLayout.grownClash(
                            moving: id, memberOf: memberOf,
                            candidate: candidate,
                            panes: paneRects(), groups: groupMetas,
                            floating: floating) else {
                            return
                        }
                    }
                    rect = NSRectOverlap.to(candidate)
                }
            }
            // Snap AFTER the collision resolve: a drag-time nudge within
            // the radius, never a pass through other windows. Skipped on
            // the shove path above (that branch returns early).
            rect = snapMovedRect(rect, moving: id, obstacles: obstacles)
            pane.setRect(rect, notifySurface: false)
            // Grouped member: the background rides live (bounds derive
            // from frames). Untracked drags leave the pink box behind
            // until mouse-up.
            if groupOf(id) != nil {
                refreshGroupViews()
                refreshOcclusion()
            }
        case .resize(let id, let zone, let rect0):
            guard let pane = panes[id] else { return }
            let world = worldPoint(event)
            var rect = rect0
            let minW = minPaneSize.width, minH = minPaneSize.height
            if zone.resizesW {
                rect.origin.x = min(world.x, rect0.maxX - minW)
                rect.size.width = rect0.maxX - rect.origin.x
            }
            if zone.resizesE { rect.size.width = max(minW, world.x - rect0.minX) }
            if zone.resizesS {
                rect.origin.y = min(world.y, rect0.maxY - minH)
                rect.size.height = rect0.maxY - rect.origin.y
            }
            if zone.resizesN { rect.size.height = max(minH, world.y - rect0.minY) }
            // Snap the zone's moving edges BEFORE the collision clamp so
            // growing into a snapped neighbor holds at the shared edge.
            // Guides re-checked after the clamp (keepSnapGuides): an
            // over-eager snap the blocker pushed back drops its line.
            let snapped = snapResizedRect(rect, rect0: rect0, zone: zone,
                                          moving: id)
            rect = snapped.rect
            // Group bounds always block, even when overlap is allowed;
            // members additionally avoid loose panes.
            let memberOf: Set<GroupID> = groupOf(id).map { Set([$0]) } ?? []
            let obstacles = GroupLayout.moveObstacles(
                moving: id, memberOf: memberOf, panes: paneRects(),
                groups: groupMetas,
                allowOverlap: GCTConfig.current.allowWindowOverlap,
                floating: floatingPanes())
            if !GCTConfig.current.allowWindowOverlap || !obstacles.isEmpty {
                let clean = Overlap.clampResize(
                    NSRectOverlap.from(rect),
                    original: NSRectOverlap.from(rect0),
                    edges: Overlap.Edges(
                        w: zone.resizesW, e: zone.resizesE,
                        s: zone.resizesS, n: zone.resizesN),
                    obstacles: obstacles, gap: currentGap())
                rect = NSRectOverlap.to(clean)
            }
            // Members: static world by default — slide the grown bounds
            // along collisions, hold when wedged. Opt-in: shove instead.
            if let memberOf = groupOf(id) {
                if GCTConfig.current.allowMouseDragToPush {
                    // Axis from growth: E/W edges push horizontally, N/S
                    // vertically; corners take the dominant growth.
                    let gw = abs(rect.width - rect0.width)
                    let gh = abs(rect.height - rect0.height)
                    let ax: (Overlap.Axis, Int)
                    if zone.resizesE || (zone.resizesW && !zone.resizesN && !zone.resizesS) {
                        ax = (.horizontal, 1)
                    } else if zone.resizesW {
                        ax = (.horizontal, -1)
                    } else if zone.resizesN {
                        ax = (.vertical, 1)
                    } else if zone.resizesS {
                        ax = (.vertical, -1)
                    } else if gw >= gh {
                        ax = (.horizontal, rect.width >= rect0.width ? 1 : -1)
                    } else {
                        ax = (.vertical, rect.height >= rect0.height ? 1 : -1)
                    }
                    let ok = shoveForeignForMember(
                        id: id, memberOf: memberOf,
                        candidate: NSRectOverlap.from(rect), from: pane.frame,
                        axis: ax)
                    guard ok else { return }
                } else {
                    var candidate = NSRectOverlap.from(rect)
                    let floating = floatingPanes()
                    if GroupLayout.grownClash(
                        moving: id, memberOf: memberOf, candidate: candidate,
                        panes: paneRects(), groups: groupMetas,
                        floating: floating) {
                        candidate = GroupLayout.slideGrownRect(
                            candidate: candidate,
                            moving: id, memberOf: memberOf,
                            panes: paneRects(), groups: groupMetas,
                            floating: floating)
                        guard !GroupLayout.grownClash(
                            moving: id, memberOf: memberOf,
                            candidate: candidate,
                            panes: paneRects(), groups: groupMetas,
                            floating: floating) else {
                            return
                        }
                    }
                    rect = NSRectOverlap.to(candidate)
                }
            }
            pane.setRect(rect, notifySurface: true)
            // Guides sit on the frame (siblings-only scope) — keep what
            // survives the collision clamp.
            keepSnapGuides(x: snapped.guidesX, y: snapped.guidesY, on: rect)
            if groupOf(id) != nil {
                refreshGroupViews()
                refreshOcclusion()
            }
        case .surfaceClick(let id, _):
            // Selection/drag inside the terminal: keep ghostty's mouse
            // position current while the button is held. Without this the
            // core only ever sees press + release, so selections never
            // extend and mouse-drag tracking never fires.
            guard let pane = panes[id] else { return }
            let local = pane.surfacePoint(at: worldPoint(event))
            pane.host?.mousePos(x: local.x, y: local.y,
                                mods: GhosttyMods(event.modifierFlags))
        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        if hud.mouseUp(event, at: viewPoint(event)) == .taken { return }
        if cableMouseUp() { return }
        defer { pendingClickFocus = nil }
        if case .control(let id, let control) = drag {
            releaseControl(id, control, event)
            return
        }
        // Opt-click (armed, never dragged): clear the arm, no pane.
        if pendingCreate != nil, isIdleDrag {
            pendingCreate = nil
            return
        }
        if case .create(let anchor) = drag {
            pendingCreate = nil
            let world = worldPoint(event)
            let drawn = snappedCreateRect(anchor: anchor, free: world)
            drag = .none
            hideSelectionBand()
            hideSnapGuides()
            snapSizeLabel?.hide()
            // Tiny box = a click, not a draw: no pane.
            if drawn.rect.width >= 40, drawn.rect.height >= 40 {
                createPane(at: drawn.rect)
            }
            return
        }
        pendingCreate = nil
        snapSizeLabel?.hide()
        if case .surfaceClick(let id, let button) = drag, let pane = panes[id] {
            let local = pane.surfacePoint(at: worldPoint(event))
            let mods = GhosttyMods(event.modifierFlags)
            pane.host?.mousePos(x: local.x, y: local.y, mods: mods)
            pane.host?.mouseButton(GHOSTTY_MOUSE_RELEASE, button, mods)
        }
        // The camera follows only after the terminal saw its release, so
        // the app gets press + release at the same geometry.
        if let click = pendingClickFocus, panes[click.id] != nil, !isPaneZoomed {
            let up = viewPoint(event)
            if hypot(up.x - click.at.x, up.y - click.at.y) <= Self.clickSlop {
                followClick(click.id)
            }
        }
        switch drag {
        case .move(let id, _, let start):
            if let pane = panes[id] { commitPointerMove(pane, from: start) }
        case .resize(let id, _, _):
            if let pane = panes[id] {
                hub.movePane(MovePane(id: id, rect: pane.meta.rect,
                                allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()))
            }
        default:
            break
        }
        if case .multiMove(let members, let starts, _) = drag {
            for id in members {
                guard let pane = panes[id], let start = starts[id] else { continue }
                commitPointerMove(pane, from: start.origin)
            }
        }
        if case .groupMove(let id, _, _, let rects0) = drag,
           let b0 = groupBoundsFrom(rects0),
           let b1 = groupBounds(id) {
            hub.moveGroup(MoveGroup(id: id,
                                      dx: Double(b1.minX - b0.minX),
                                      dy: Double(b1.minY - b0.minY),
                                      allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()))
            refreshGroupViews()
        }
        if case .select = drag {
            finishSelectionBand()
        }
        drag = .none
        hideSelectionBand()
        hideSnapGuides()
    }

    private func commitPointerMove(_ pane: PaneView, from start: CGPoint) {
        let rect = pane.meta.rect
        // Tiny moves are normal alignment. A substantial move is a layout
        // decision; keep the resulting position on subsequent compactions.
        let distance = hypot(rect.x - start.x, rect.y - start.y)
        let parked = distance >= max(24, min(rect.w, rect.h) * 0.15)
        hub.movePane(MovePane(id: pane.id, rect: rect,
                              allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap(),
                              manualPlacement: parked ? true : nil))
    }

    // A titlebar dot let go: it fires only if the pointer is still on it.
    // Each one is an action the keyboard already has, run on this pane.
    //
    //   close  ⌘W   float  ⌘F   zoom  ⌘Z  (⌥ = camera zoom, ⌘⇧Z)   ⋯  the right-click menu
    private func releaseControl(_ id: PaneID, _ control: TitleControl, _ event: NSEvent) {
        drag = .none
        panes[id]?.setControlPressed(nil)

        guard let pane = panes[id],
              pane.control(at: worldPoint(event), camera: camera.scale) == control else {
            return
        }

        switch control {
        case .close: perform(.closePane)
        case .float: perform(.toggleFloating)
        case .zoom: perform(event.modifierFlags.contains(.option) ? .cameraZoomPane : .zoomPane)
        case .menu: showTitlebarMenu(id, at: event)
        }
    }

    // MARK: Right button — selection + groups live here
    // Left-click drags on empty space pan; the right button is free (no
    // rightMouseDown override existed, and surface clicks only forward
    // left/right presses that START on a pane). So: right-drag on empty
    // space rubber-bands panes into a STAGED MULTI-SELECT (no grouping
    // until asked); right-click with a live selection pops the selection
    // menu (group / close / clear); right-click on a group background
    // pops its menu (rename, color, ungroup); right-click on empty space
    // pans nothing and shows the canvas menu (new pane here).
    override func rightMouseDown(with event: NSEvent) {
        closeOverlays()
        window?.makeFirstResponder(self)
        if hud.rightMouseDown(event, at: viewPoint(event)) == .taken { return }

        let world = worldPoint(event)
        if let pane = topPane(at: world) {
            // Titlebar right-click: pane/group membership menu (the
            // terminal keeps left-clicks). Border right-clicks land
            // here too: resizeZone covers side/bottom chrome, and the
            // titlebar carve-out in resizeZone returns nil on the
            // top-center band — any chrome right-click that isn't a
            // resize grab shows the menu. Surface right-clicks still
            // forward to the terminal (vim/tmux expect them).
            if !pane.surfaceContains(world),
               pane.resizeZone(at: world, screenTolerance: camera.screenToWorldDistance(5)) == nil {
                focusPane(pane.id)
                showTitlebarMenu(pane.id, at: event)
                return
            }
            focusPane(pane.id)
            let local = pane.surfacePoint(at: world)
            let mods = GhosttyMods(event.modifierFlags)
            pane.host?.mousePos(x: local.x, y: local.y, mods: mods)
            pane.host?.mouseButton(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT,
                                   mods)
            drag = .surfaceClick(id: pane.id, button: GHOSTTY_MOUSE_RIGHT)
            return
        }
        if topGroup(at: world) != nil {
            // Click (no drag): menu on rightMouseUp. Possible drag:
            // arm a pending group move; rightMouseDragged confirms it.
            pendingRightGroup = world
            return
        }
        drag = .select(anchor: world)
        selectionBand = (anchor: world, current: world)
        showSelectionBand()
    }

    override func rightMouseDragged(with event: NSEvent) {
        if hud.mouseDragged(event, at: viewPoint(event)) == .taken { return }

        // Rubber-band follows the right drag (started on empty space).
        if case .select(let anchor) = drag {
            selectionBand = (anchor: anchor, current: worldPoint(event))
            showSelectionBand()
            return
        }
        // Right-press started on a terminal: same selection/drag forwarding
        // as left (AppKit sends these to rightMouseDragged, not
        // mouseDragged).
        if case .surfaceClick(let id, _) = drag, let pane = panes[id] {
            let local = pane.surfacePoint(at: worldPoint(event))
            pane.host?.mousePos(x: local.x, y: local.y,
                                mods: GhosttyMods(event.modifierFlags))
            return
        }
        // Group background + right drag = same whole-group move as left.
        if pendingRightGroup != nil {
            let world = worldPoint(event)
            guard let g = topGroup(at: pendingRightGroup ?? world),
                  let b = groupBounds(g.id) else {
                pendingRightGroup = nil
                return
            }
            var rects = [PaneID: NSRect]()
            for m in groupMetas[g.id]?.members ?? [] {
                if let p = panes[m] { rects[m] = p.frame }
            }
            drag = .groupMove(id: g.id,
                              grabDelta: CGPoint(x: world.x - b.minX,
                                                 y: world.y - b.minY),
                              members: Array(rects.keys), rects0: rects)
            pendingRightGroup = nil
            return
        }
        super.rightMouseDragged(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        if hud.mouseUp(event, at: viewPoint(event)) == .taken { return }

        let world = worldPoint(event)
        // Release of a terminal right-click: forward the release.
        if case .surfaceClick(let id, let button) = drag,
           let pane = panes[id] {
            let local = pane.surfacePoint(at: world)
            let mods = GhosttyMods(event.modifierFlags)
            pane.host?.mousePos(x: local.x, y: local.y, mods: mods)
            pane.host?.mouseButton(GHOSTTY_MOUSE_RELEASE, button, mods)
            drag = .none
            return
        }
        // End of a rubber-band or group move: shared finish path. A tiny
        // band is a plain right-click (empty canvas starts the band on
        // press, so release always lands here): clear it and fall through
        // to the menu. Real drags stage the selection instead.
        if case .select = drag {
            if let band = selectionBand {
                let r = selectionRect(band)
                // Click-vs-drag in SCREEN points (constant feel at any
                // zoom); tiny in both axes = a plain right-click.
                let w = camera.worldToScreenDistance(r.width)
                let h = camera.worldToScreenDistance(r.height)
                if w <= 8 || h <= 8 {
                    drag = .none
                    hideSelectionBand()
                } else {
                    mouseUp(with: event)
                    return
                }
            } else {
                drag = .none
            }
        }
        if case .groupMove = drag {
            mouseUp(with: event)
            return
        }
        // Plain right-click: one unified menu on any non-pane click
        // (empty space or group background) — selection actions when a
        // selection is live, group actions on its background, always
        // with "New pane here". Right-clicks ON a pane still go to the
        // terminal (vim / tmux expect them).
        pendingRightGroup = nil
        if topPane(at: world) == nil {
            showCanvasMenu(at: event, world: world)
        }
    }
    // Group menu construction now lives in showCanvasMenu (unified menu).
    // Kept as a redirect so any external callers still land correctly.
    func showGroupMenu(_ id: GroupID, at event: NSEvent) {
        guard let b = groupBounds(id) else { return }
        showCanvasMenu(at: event, world: CGPoint(x: b.midX, y: b.midY))
    }
    // Titlebar/chrome right-click: membership for THIS pane. Same-owner
    // groups get an "Add to <name>" entry (or "Remove from <name>" when
    // already in it); "New group…" prompts for a name and starts a
    // group with this pane (+ a same-host staged selection when live).
    func showTitlebarMenu(_ id: PaneID, at event: NSEvent) {
        let menu = NSMenu()
        let owner = hub.owner(of: id) ?? "local"
        let current = groupOf(id)

        let rename = NSMenuItem(title: "Rename…",
                                action: #selector(renamePaneFromMenu(_:)),
                                keyEquivalent: "")
        rename.target = self
        rename.representedObject = id.uuid.uuidString
        menu.addItem(rename)

        // Custom name set: offer the way back to the auto name.
        if panes[id]?.meta.name != nil {
            let reset = NSMenuItem(title: "Use auto name",
                                   action: #selector(resetPaneNameFromMenu(_:)),
                                   keyEquivalent: "")
            reset.target = self
            reset.representedObject = id.uuid.uuidString
            menu.addItem(reset)
        }
        if let pane = panes[id], !pane.meta.floating {
            let title = pane.meta.manuallyPlaced ? "Allow Workspace to Move This Pane" : "Keep Position in Workspace"
            let position = NSMenuItem(title: title,
                                      action: #selector(toggleManualPlacementFromMenu(_:)), keyEquivalent: "")
            position.target = self
            position.representedObject = id.uuid.uuidString
            menu.addItem(position)
        }
        menu.addItem(.separator())

        if let g = current, let meta = groupMetas[g] {
            let title = NSMenuItem(title: "In group: \(meta.name ?? "Group")",
                                   action: nil, keyEquivalent: "")
            title.isEnabled = false
            menu.addItem(title)
            let remove = NSMenuItem(title: "Remove from \(meta.name ?? "group")",
                                    action: #selector(removePaneFromGroupMenu(_:)),
                                    keyEquivalent: "")
            remove.target = self
            remove.representedObject = id.uuid.uuidString
            menu.addItem(remove)
            menu.addItem(.separator())
        }
        let others = groupMetas.values.filter {
            $0.id != current && !$0.members.isEmpty
                && hub.groupOwner(of: $0.id) == owner
        }.sorted { ($0.name ?? "") < ($1.name ?? "") }
        if !others.isEmpty {
            let add = NSMenuItem(title: "Add to group", action: nil, keyEquivalent: "")
            let sub = NSMenu(title: "Add to group")
            sub.autoenablesItems = false
            for g in others {
                let item = NSMenuItem(title: g.name ?? "Group",
                                      action: #selector(addPaneToGroupMenu(_:)),
                                      keyEquivalent: "")
                item.target = self
                item.representedObject = id.uuid.uuidString + "|" + g.id.uuid.uuidString
                sub.addItem(item)
            }
            add.submenu = sub
            menu.addItem(add)
        }
        let fresh = NSMenuItem(title: "New group…",
                               action: #selector(newGroupForPaneMenu(_:)),
                               keyEquivalent: "")
        fresh.target = self
        fresh.representedObject = id.uuid.uuidString
        menu.addItem(fresh)
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func toggleManualPlacementFromMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let id = PaneID(string: raw), let pane = panes[id] else { return }
        hub.movePane(MovePane(id: id, rect: NSRectOverlap.from(worldFrame(pane)),
                              manualPlacement: !pane.meta.manuallyPlaced))
    }

    // Right-click on non-pane canvas: ONE menu, always. Group background
    // adds rename/color/ungroup; a live selection adds group/close/
    // clear; "New pane here" is always present.
    func showCanvasMenu(at event: NSEvent, world: CGPoint) {
        let menu = NSMenu()
        let groupBG = topGroup(at: world)
        let sel = liveSelected()

        if !sel.isEmpty {
            let title = NSMenuItem(title: "\(sel.count) panes selected",
                                   action: nil, keyEquivalent: "")
            title.isEnabled = false
            menu.addItem(title)

            let group = NSMenuItem(title: "Group selection…",
                                   action: #selector(groupSelectionFromMenu(_:)),
                                   keyEquivalent: "")
            group.target = self
            menu.addItem(group)

            let close = NSMenuItem(title: "Close \(sel.count) \(sel.count == 1 ? "pane" : "panes")",
                                   action: #selector(closeSelectionFromMenu(_:)),
                                   keyEquivalent: "")
            close.target = self
            menu.addItem(close)

            let clear = NSMenuItem(title: "Clear selection",
                                   action: #selector(clearSelectionFromMenu(_:)),
                                   keyEquivalent: "")
            clear.target = self
            menu.addItem(clear)
            menu.addItem(.separator())
        }

        if let g = groupBG, let meta = groupMetas[g.id] {
            let id = g.id
            let title = NSMenuItem(title: meta.name ?? "Group", action: nil,
                                   keyEquivalent: "")
            title.isEnabled = false
            menu.addItem(title)

            let rename = NSMenuItem(title: "Rename group…",
                                    action: #selector(renameGroupFromMenu(_:)),
                                    keyEquivalent: "")
            rename.target = self
            rename.representedObject = id.uuid.uuidString
            menu.addItem(rename)

            let colors = NSMenuItem(title: "Group color", action: nil, keyEquivalent: "")
            colors.submenu = GroupColor.menu(
                title: "Group color", target: self,
                pick: #selector(recolorGroupFromMenu(_:)),
                custom: #selector(customGroupColorFromMenu(_:)),
                scope: id.uuid.uuidString)
            menu.addItem(colors)

            let ungroup = NSMenuItem(title: "Ungroup",
                                     action: #selector(ungroupFromMenu(_:)),
                                     keyEquivalent: "")
            ungroup.target = self
            ungroup.representedObject = id.uuid.uuidString
            menu.addItem(ungroup)
            menu.addItem(.separator())
        }

        let here = NSMenuItem(title: "New pane here",
                              action: #selector(newPaneHereFromMenu(_:)),
                              keyEquivalent: "")
        here.target = self
        here.representedObject = NSStringFromPoint(world)
        menu.addItem(here)
        // Remote spawn + session switch live in CanvasSessions.
        if let remote = remotePaneMenuItem(at: world) {
            menu.addItem(remote)
        }
        if let sessions = sessionMenuItem() {
            menu.addItem(sessions)
        }
        let arrangeScope: ArrangeScope = !sel.isEmpty ? .selection
            : groupBG.map { .group($0.id) } ?? .all
        menu.addItem(.separator())
        GCTMenus.arrangeItems(scope: arrangeScope, target: self).forEach(menu.addItem)
        menu.addItem(.separator())
        let snap = NSMenuItem(
            title: GCTConfig.current.snapping
                ? "Snapping: on" : "Snapping: off",
            action: #selector(toggleSnappingFromMenu(_:)),
            keyEquivalent: "")
        snap.target = self
        snap.state = GCTConfig.current.snapping ? .on : .off
        menu.addItem(snap)
        // popUp (not popUpContextMenu): the contextual path lets AppKit
        // append system items like AutoFill, which makes no sense here
        // (same fix as the status-bar menus in StatusBarView).
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
    @objc func groupSelectionFromMenu(_ sender: NSMenuItem) {
        groupStagedSelection()
    }

    @objc func closeSelectionFromMenu(_ sender: NSMenuItem) {
        closeSelection()
    }

    @objc func clearSelectionFromMenu(_ sender: NSMenuItem) {
        clearSelection()
    }

    @objc func toggleSnappingFromMenu(_ sender: NSMenuItem) {
        toggleSnapping()
    }

    @objc func renamePaneFromMenu(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String,
              let id = PaneID(string: s) else { return }
        renamePane(id)
    }

    @objc func resetPaneNameFromMenu(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String,
              let id = PaneID(string: s) else { return }
        hub.renamePane(RenamePane(id: id, name: nil))
    }

    @objc func renameGroupFromMenu(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String,
              let u = UUID(uuidString: s) else { return }
        promptRenameGroup(GroupID(u))
    }

    @objc func recolorGroupFromMenu(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String else { return }
        let parts = s.split(separator: "|").map(String.init)
        guard parts.count == 2, let u = UUID(uuidString: parts[0]) else { return }
        recolorGroup(GroupID(u), spec: GroupStyle.sanitizedColor(parts[1]))
    }

    @objc func customGroupColorFromMenu(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String,
              let u = UUID(uuidString: s) else { return }
        pickCustomGroupColor(GroupID(u))
    }

    // System color panel for one group; the pick lands on mouse-up (not
    // continuous) so a drag doesn't flood the daemon with updates.
    func pickCustomGroupColor(_ id: GroupID) {
        guard let g = groupMetas[id] else { return }
        colorPanelGroup = id
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        panel.isContinuous = false
        panel.color = GroupColor.resolve(g.color, key: g.name ?? id.uuid.uuidString)
        panel.setTarget(self)
        panel.setAction(#selector(groupColorPanelPicked(_:)))
        panel.orderFront(nil)
    }

    @objc private func groupColorPanelPicked(_ sender: NSColorPanel) {
        guard let id = colorPanelGroup else { return }
        recolorGroup(id, spec: GroupStyle.sanitizedColor(sender.color.gctHexString))
    }

    // nil spec = auto (hash of the name).
    func recolorGroup(_ id: GroupID, spec: String?) {
        guard var g = groupMetas[id] else { return }
        g.color = spec
        groupMetas[id] = g
        refreshGroupViews()
        hub.updateGroup(UpdateGroup(id: id, name: g.name,
                                      color: g.color, members: g.members))
    }

    @objc func ungroupFromMenu(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String,
              let u = UUID(uuidString: s) else { return }
        ungroup(GroupID(u))
    }
    // "pane|group": add the pane to the group's members (same host),
    // making room as needed; evicts it from any other group.
    @objc func addPaneToGroupMenu(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String else { return }
        let parts = s.split(separator: "|").map(String.init)
        guard parts.count == 2,
              let pu = UUID(uuidString: parts[0]),
              let gu = UUID(uuidString: parts[1]) else { return }
        let pid = PaneID(pu), gid = GroupID(gu)
        guard panes[pid] != nil, var g = groupMetas[gid],
              hub.groupOwner(of: gid) == hub.owner(of: pid) else { return }
        guard !g.members.contains(pid) else { return }
        // Make room first (park the pane against the group, push whatever
        // its grown border would hit), then join. Moves go out before the
        // membership so the daemon's admission sees them. No side fits:
        // beep, the daemon would refuse the join anyway.
        guard applyJoinPlan(pid, gid) == .planned else {
            NSSound.beep()
            return
        }
        g.members.append(pid)
        groupMetas[gid] = g
        refreshGroupViews()
        hub.updateGroup(UpdateGroup(id: gid, name: g.name,
                                      color: g.color, members: g.members))
    }
    // "pane": drop the pane from its current group. A solo leftover
    // stays as a 1-member named group (daemon broadcasts prune dead
    // members, not live ones).
    @objc func removePaneFromGroupMenu(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String,
              let u = UUID(uuidString: s) else { return }
        let pid = PaneID(u)
        guard let gid = groupOf(pid), var g = groupMetas[gid] else { return }
        g.members.removeAll { $0 == pid }
        groupMetas[gid] = g
        refreshGroupViews()
        hub.updateGroup(UpdateGroup(id: gid, name: g.name,
                                      color: g.color, members: g.members))
        clearGroupBounds(pid)
    }

    // Relocate the joiner and shove blockers per GroupLayout.joinPlan.
    // Applied live and persisted per pane (same as member shoves).
    private enum JoinResult { case planned, noRoom }

    private func applyJoinPlan(_ pid: PaneID, _ gid: GroupID) -> JoinResult {
        guard let plan = GroupLayout.joinPlan(
            pid, into: gid, panes: paneRects(), groups: groupMetas,
            floating: floatingPanes(), gap: currentGap()) else { return .noRoom }

        // Shoved panes first, joiner last: the daemon resolves each move
        // against current frames, so the joiner's spot must already be empty.
        var moves = Array(plan.moves)
        moves.append((pid, plan.rect))
        for (mid, r) in moves {
            guard let pane = panes[mid], NSRectOverlap.to(r) != worldFrame(pane) else { continue }
            glidePanes([PaneRect(id: mid, rect: r)])
            hub.movePane(MovePane(
                id: mid, rect: r,
                allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()))
        }
        return .planned
    }

    // A pane removed from the middle of a group still sits inside the
    // remaining border. Push it clear with the same resolve a drag uses,
    // so no loose pane lies within a group (it would wedge group drags).
    private func clearGroupBounds(_ pid: PaneID) {
        guard let pane = panes[pid] else { return }
        let obstacles = GroupLayout.moveObstacles(
            moving: pid, memberOf: [], panes: paneRects(),
            groups: groupMetas,
            allowOverlap: GCTConfig.current.allowWindowOverlap,
            floating: floatingPanes())
        let clean = NSRectOverlap.to(gapResolve(
            NSRectOverlap.from(worldFrame(pane)), obstacles: obstacles))
        guard clean != worldFrame(pane) else { return }

        glidePanes([PaneRect(id: pid, rect: NSRectOverlap.from(clean))])
        hub.movePane(MovePane(
            id: pid, rect: pane.meta.rect,
            allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()))
    }
    // "pane": prompt for a name, start a group with this pane (+ a
    // live same-host staged selection). The daemon admits each member
    // only while the grown bounds stay clear; refusals stay groupless.
    @objc func newGroupForPaneMenu(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String,
              let u = UUID(uuidString: s) else { return }
        let pid = PaneID(u)
        guard panes[pid] != nil else { return }
        promptName(title: "New group", initial: "Group \(groupMetas.count + 1)") { [weak self] name in
            guard let self else { return }
            var members = [pid]
            let sel = self.liveSelected().filter {
                $0 != pid && (self.hub.owner(of: $0) ?? "local") == (self.hub.owner(of: pid) ?? "local")
            }
            members.append(contentsOf: sel)
            self.createGroup(members: members, name: name)
            self.clearSelection()
        }
    }

    @objc func newPaneHereFromMenu(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String else { return }
        let p = NSPointFromString(s)
        let cwd = focusedCwd(onPeer: nil)
        var r = newPaneRect()
        r.origin = CGPoint(x: p.x - r.width / 2, y: p.y - r.height / 2)
        let obstacles = GroupLayout.creationObstacles(
            paneRects: paneRects(),
            groups: groupMetas,
            allowOverlap: GCTConfig.current.allowWindowOverlap,
            floating: floatingPanes())
        if !GCTConfig.current.allowWindowOverlap || !obstacles.isEmpty {
            r = NSRectOverlap.to(gapResolve(NSRectOverlap.from(r),
                                            obstacles: obstacles))
        }
        askPane(CreatePane(
            rect: Rect(x: r.minX, y: r.minY, w: r.width, h: r.height),
            cwd: cwd,
            allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()), owner: session)
    }


    @objc func newRemotePaneFromMenu(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String else { return }
        let parts = s.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let host = parts[0]
        let p = NSPointFromString(parts[1])
        guard sessionPeers.first(where: { $0.name == host })?.up == true else { return }
        // Same placement as "New pane here": the pane takes its slot in this
        // session's layout, the peer only runs the pty.
        var r = newPaneRect()
        r.origin = CGPoint(x: p.x - r.width / 2, y: p.y - r.height / 2)
        let obstacles = GroupLayout.creationObstacles(
            paneRects: paneRects(),
            groups: groupMetas,
            allowOverlap: GCTConfig.current.allowWindowOverlap,
            floating: floatingPanes())
        if !GCTConfig.current.allowWindowOverlap || !obstacles.isEmpty {
            r = NSRectOverlap.to(gapResolve(NSRectOverlap.from(r),
                                            obstacles: obstacles))
        }
        askPane(CreatePane(
            rect: Rect(x: r.minX, y: r.minY, w: r.width, h: r.height),
            allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap(),
            host: host), owner: session)
    }
    override func mouseMoved(with event: NSEvent) {
        // Hover routing: the pane under the cursor gets position updates
        // (link highlighting, hover shapes), not just the focused pane.
        // Ghostty treats (-1,-1) as "left the viewport", so tell the old
        // focus it left when the cursor moves onto another pane/empty.
        let world = worldPoint(event)
        let mods = GhosttyMods(event.modifierFlags)
        if hud.mouseMoved(at: viewPoint(event), mods: mods) == .taken {
            dropWorldHover(mods)
            return
        }

        let hovered = topPane(at: world)
        if GCTConfig.current.focusFollowsMouse, let h = hovered,
           h.id != focusedID, !isResizingOrMoving, !overlayOpen {
            focusPane(h.id, raise: false)
        }
        if let h = hovered {
            let local = h.surfacePoint(at: world)
            h.host?.mousePos(x: local.x, y: local.y, mods: mods)
        }
        if let id = focusedID, id != hovered?.id,
           let pane = panes[id] {
            pane.host?.mousePos(x: -1, y: -1, mods: mods)
        }

        // An unfocused pane the cursor left drops its link hover too
        // (else its underline and the hand cursor linger).
        if let id = hoverID, id != hovered?.id, id != focusedID, let pane = panes[id] {
            pane.host?.mousePos(x: -1, y: -1, mods: mods)
        }
        if let id = hoverID, id != hovered?.id {
            panes[id]?.setControlHover(.away)
        }
        if let h = hovered {
            h.setControlHover(h.controlHover(at: world, camera: camera.scale))
        }
        hoverID = hovered?.id
    }

    // The cursor is over a HUD: the world pane beneath it hears nothing.
    private func dropWorldHover(_ mods: ghostty_input_mods_e) {
        if let id = focusedID, let pane = panes[id] {
            pane.host?.mousePos(x: -1, y: -1, mods: mods)
        }
        if let id = hoverID, let pane = panes[id] {
            pane.host?.mousePos(x: -1, y: -1, mods: mods)
            pane.setControlHover(.away)
        }
        hoverID = nil
    }

    // Re-run ghostty's link lookup under the cursor with fresh mods. It
    // only looks when the cell changes, so leave the viewport first:
    //   (-1,-1) -> (x,y)   forget the cell, then land on it again
    private func relink(_ pane: PaneView, at world: CGPoint, _ flags: NSEvent.ModifierFlags) {
        let local = pane.surfacePoint(at: world)
        let mods = GhosttyMods(flags)
        pane.host?.mousePos(x: -1, y: -1, mods: mods)
        pane.host?.mousePos(x: local.x, y: local.y, mods: mods)
    }

    // ⌘ arms links. The focused pane hears it as a key event; a hovered
    // unfocused pane (click-to-focus) needs it as a mouse position.
    private func relinkHovered(_ event: NSEvent) {
        let cmd = event.modifierFlags.contains(.command)
            || Self.cmdKeyCodes.contains(event.keyCode)
        guard cmd, let window else { return }

        let view = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let world = camera.screenToWorld(view)
        guard let pane = topPane(at: world), pane.id != focusedID,
              pane.surfaceContains(world) else { return }
        relink(pane, at: world, event.modifierFlags)
    }

    // A resize/move drag owns the cursor: focus-follows-mouse must not
    // steal focus mid-gesture.
    private var isResizingOrMoving: Bool {
        switch drag {
        case .resize, .move, .multiMove, .groupMove, .create: return true
        default: return false
        }
    }

    // Trackpad vs wheel: smooth-scroll mice (Logitech etc.) report
    // precise deltas just like a trackpad, but only real touch devices
    // tag events with a scroll phase or momentum phase. Wheels zoom.
    private func isTrackpadScroll(_ event: NSEvent) -> Bool {
        !event.phase.isEmpty || !event.momentumPhase.isEmpty
    }

    override func scrollWheel(with event: NSEvent) {
        // Hover routes the scroll: over a terminal surface it goes to the
        // terminal (scrollback, alt-screen, mouse reporting — the core
        // decides). Everywhere else is map-like: a trackpad two-finger
        // drag pans, a mouse wheel zooms at the cursor, and pinch
        // (magnify) zooms. Wheel vs trackpad splits on scroll phase
        // (smooth-scroll mice report precise deltas but no phase). No
        // modifier needed. Deltas already honor the user's
        // scroll-direction preference; momentum-phase events take the
        // same path, giving inertial pan for free.
        // Shape mirrors Ghostty's own SurfaceView: raw deltas (2x for
        // precise devices), precision+momentum packed into scroll mods.
        if hud.scroll(event, at: viewPoint(event)) == .taken { return }
        if GCTConfig.current.scrollOnTerminalHover {
            let world = worldPoint(event)
            // The gesture's first event picks the owner (terminal under
            // the cursor, else canvas) and the momentum tail keeps it:
            // a canvas pan coasts across terminals without snagging, a
            // terminal flick keeps scrolling its scrollback. Wheel
            // events carry no phases and re-pick every tick.
            let momentum = event.momentumPhase != []
            var unowned = false
            if case .none = scrollOwner { unowned = true }
            if !momentum && (unowned || event.phase.contains(.began) || event.phase == []) {
                if let pane = topPane(at: world), pane.surfaceContains(world) {
                    scrollOwner = .terminal(pane.id)
                } else {
                    scrollOwner = .canvas
                }
            }
            // Release at the end of inertia, or right away for wheel
            // ticks. A finger-lift (phase .ended) may still coast, so it
            // keeps the owner; the next .began re-picks anyway.
            defer {
                let wheel = !momentum && event.phase == []
                if wheel || event.momentumPhase.contains(.ended)
                    || event.momentumPhase.contains(.cancelled) {
                    scrollOwner = .none
                }
            }
            if case .terminal(let id) = scrollOwner, let pane = panes[id] {
                let m = event.hasPreciseScrollingDeltas ? 2.0 : 1.0
                pane.host?.mouseScroll(x: event.scrollingDeltaX * m,
                                       y: event.scrollingDeltaY * m,
                                       mods: GhosttyScrollMods(event))
                return
            }
            // Pane zoom holds the camera: gestures off-pane would zoom
            // out from under the zoomed pane and strand it. Terminal hover
            // scroll still reaches the pane above.
            guard !isPaneZoomed else { return }
            cancelCameraAnim()
            let p = viewPoint(event)
            if isTrackpadScroll(event) {
                // Grab-style on both axes (matches left-drag empty-space
                // pan, which adds the pointer delta): vertical deltas
                // arrive preference-inverted (natural scroll) so they
                // subtract; horizontal deltas don't (platform quirk), so
                // they add. Symmetric `-=` reads scrollbar-style on X —
                // a left/right flick coasts the wrong way.
                camera.offset.x += event.scrollingDeltaX
                camera.offset.y -= event.scrollingDeltaY
            } else {
                camera.zoom(at: p, factor: exp(-event.scrollingDeltaY / 400))
            }
            rebasePanDrag(around: p)
            applyCamera()
            return
        }
        // Legacy path (scroll-on-terminal-hover = false): trackpad
        // scroll pans, shift+wheel (which macOS delivers as a
        // horizontal scroll) goes to the terminal, plain wheel zooms.
        if isTrackpadScroll(event)
            && event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty {
            guard !isPaneZoomed else { return }
            cancelCameraAnim()
            camera.offset.x += event.scrollingDeltaX
            camera.offset.y -= event.scrollingDeltaY
            rebasePanDrag(around: viewPoint(event))
            applyCamera()
            return
        }
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            || event.modifierFlags.contains(.shift) {
            let pane = topPane(at: worldPoint(event)) ?? focusedID.flatMap { panes[$0] }
            pane?.host?.mouseScroll(x: event.scrollingDeltaX,
                                    y: event.scrollingDeltaY,
                                    mods: GhosttyScrollMods(event))
            return
        }
        guard !isPaneZoomed else { return }
        cancelCameraAnim()
        let p = viewPoint(event)
        camera.zoom(at: p, factor: exp(-event.scrollingDeltaY / 400))
        rebasePanDrag(around: p)
        applyCamera()
    }

    // Pinch: zoom anchored at the cursor. Per-event magnification is a
    // delta since the last event, so 1+m composes into the full gesture.
    override func magnify(with event: NSEvent) {
        guard !isPaneZoomed, hud.pane(at: viewPoint(event)) == nil else { return }
        cancelCameraAnim()
        let p = viewPoint(event)
        camera.zoom(at: p, factor: 1 + event.magnification)
        rebasePanDrag(around: p)
        applyCamera()
    }

    // Two-finger double-tap: actual size (1.0) when zoomed out, fit-all
    // when at/above it. Above 1.0 the terminal raster magnifies (soft);
    // per-pane cmd-+/- stays sharp. Exits a pane zoom first (same as fit).
    override func smartMagnify(with event: NSEvent) {
        guard hud.pane(at: viewPoint(event)) == nil else { return }

        if isPaneZoomed { exitZoomThenFit(); return }
        if camera.scale >= 1.0 - 0.001 {
            fitAll()
            return
        }
        var target = camera
        target.zoom(at: viewPoint(event), factor: 1.0 / camera.scale)
        animateCamera(to: target)
    }

    // Manual camera input cancels an in-flight focus/fit animation so the
    // gesture owns the camera immediately instead of fighting the timer.
    private func cancelCameraAnim() {
        cameraAnim?.0.invalidate()
        cameraAnim = nil
    }

    // Gestures move the camera outside the left-drag pan math; rebase an
    // in-progress pan so the next mouseDragged continues from the new
    // camera instead of snapping back to the drag start.
    private func rebasePanDrag(around p: CGPoint) {
        if case .pan(let start, _) = drag {
            drag = .pan(start: start, offset0: CGPoint(
                x: camera.offset.x - (p.x - start.x),
                y: camera.offset.y - (p.y - start.y)))
        }
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        // Doom fallback: the toggle combo works locally while frontmost.
        // When Carbon registration succeeded, the system eats the combo
        // before it reaches us, so this only fires when the global
        // hotkey failed (or doom is off and a stale config still names
        // the toggle). Posts a notification; the DoomController toggles.
        if GCTConfig.current.doom.enabled,
           let t = GCTConfig.current.doom.toggle,
           t.matches(event) || t.matchesKeyCode(event) {
            NotificationCenter.default.post(name: .gctToggleDoom, object: nil)
            return
        }
        // App shortcuts first: the config's keybinds, scripts' bindings, modes.
        if routeKey(event) { return }

        passKey(event)
    }

    // The key goes to the focused terminal, as if nothing had claimed it.
    func passKey(_ event: NSEvent) {
        guard let host = focusedHost else {
            super.keyDown(with: event)
            return
        }

        handleKey(event, to: host)
    }

    // Actions that read or write the focused pane's world frame. A pane
    // zoom parks that frame at fake fullscreen geometry, so restore the
    // real one first.
    private static let frameActions: Set<GCTAction> = [
        .newPane, .moveFocusAbove, .moveFocusBelow, .moveFocusLeft,
        .moveFocusRight, .openNewAbove, .openNewBelow, .openNewLeft,
        .openNewRight, .growAbove, .growBelow, .growLeft, .growRight,
        .shrinkAbove, .shrinkBelow, .shrinkLeft, .shrinkRight,
        .cameraZoomPane, .moveWindowToSnap, .toggleFloating, .toggleHud,
    ]

    private func perform(_ action: GCTAction) {
        if Self.frameActions.contains(action) { exitZoomRestore() }
        switch action {
        case .newPane: newPane()
        case .closePane: closeSelectedOrFocused()
        case .renamePane: renameFocusedOrGroup()
        case .moveFocusAbove: moveFocus(.above)
        case .moveFocusBelow: moveFocus(.below)
        case .moveFocusLeft: moveFocus(.left)
        case .moveFocusRight: moveFocus(.right)
        case .openNewAbove: newPane(direction: .above)
        case .openNewBelow: newPane(direction: .below)
        case .openNewLeft: newPane(direction: .left)
        case .openNewRight: newPane(direction: .right)
        case .growAbove: resizeFocused(edge: .above, grow: true)
        case .growBelow: resizeFocused(edge: .below, grow: true)
        case .growLeft: resizeFocused(edge: .left, grow: true)
        case .growRight: resizeFocused(edge: .right, grow: true)
        case .shrinkAbove: resizeFocused(edge: .above, grow: false)
        case .shrinkBelow: resizeFocused(edge: .below, grow: false)
        case .shrinkLeft: resizeFocused(edge: .left, grow: false)
        case .shrinkRight: resizeFocused(edge: .right, grow: false)
        case .switcher: toggleSwitcher()
        case .commandPalette: togglePalette()
        case .fitAll: exitZoomThenFit()
        case .zoomPane: toggleZoomPane()
        case .cameraZoomPane: cameraZoomFocused()
        case .copy: copyFromFocused()
        case .paste: pasteIntoFocused()
        case .groupSelection: groupStagedSelection()
        case .ungroup:
            if let id = focusedID, let gid = groupOf(id) { ungroup(gid) }
        case .toggleFloating: toggleFloating()
        case .toggleHud: toggleHud()
        case .toggleHudVisible: toggleHudVisible()
        case .togglePaneSelection:
            if let id = focusedID { toggleSelected(id) }
        case .clearPaneSelection: clearSelection()
        case .toggleSnapping: toggleSnapping()
        case .moveWindowToSnap: snapFocusedToNearest()
        case .reloadConfig: reloadConfig()
        case .nextSession: nextSession()
        case .connectToSession: connectToSession()
        case .relaxLayout: compactWorkspace()
        case .explainWorkspace: explainWorkspace()
        case .commandGroupAssign1, .commandGroupRecall1,
             .commandGroupAssign2, .commandGroupRecall2,
             .commandGroupAssign3, .commandGroupRecall3,
             .commandGroupAssign4, .commandGroupRecall4,
             .commandGroupAssign5, .commandGroupRecall5,
             .commandGroupAssign6, .commandGroupRecall6,
             .commandGroupAssign7, .commandGroupRecall7,
             .commandGroupAssign8, .commandGroupRecall8,
             .commandGroupAssign9, .commandGroupRecall9:
            runCommandGroup(action)
        }
    }

    // Every pane's titlebar shows the slots it is in. All sessions, not just
    // the viewed one: reassigning a slot also un-badges a parked session's panes.
    private func badgeCommandGroups() {
        for canvas in canvases.values {
            for (id, pane) in canvas.panes {
                pane.commandSlots = commandGroups.slots(holding: id)
            }
        }
    }

    // Assign: remember the selection (this session's only: selection is
    // per session). Recall: show that session, select the members, fit them.
    private func runCommandGroup(_ action: GCTAction) {
        guard let (op, slot) = action.commandGroup else {
            return
        }

        switch op {
        case .assign:
            commandGroups.assign(slot, owner: session, ids: Set(liveSelected()))
            badgeCommandGroups()
        case .recall:
            guard let held = commandGroups.recall(slot) else {
                return
            }

            _ = exitZoomRestore()
            switchSession(to: held.owner) { [weak self] in
                self?.setSelected(held.ids)
                self?.fitAll(only: held.ids)
            }
        }
    }

    // Rename targets the focused pane's GROUP when it has one (the name
    // shows on the background), else the pane itself.
    func renameFocusedOrGroup() {
        if let id = focusedID, let gid = groupOf(id) {
            promptRenameGroup(gid)
        } else if let id = focusedID {
            renamePane(id)
        }
    }

    // cmd+g with no staged selection renames the focused pane's group
    // (no group = no-op). With a 2+ staged selection, groupStagedSelection
    // (the perform path) creates the group instead.
    func promptGroupSelection() {
        if let id = focusedID, let gid = groupOf(id) {
            promptRenameGroup(gid)
        }
    }

    func promptRenameGroup(_ id: GroupID) {
        promptName(title: "Rename group",
                   initial: groupMetas[id]?.name ?? "") { [weak self] name in
            self?.renameGroup(id, name: name)
        }
    }

    func promptName(title: String, initial: String,
                    done: @escaping (String?) -> Void) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = initial
        alert.accessoryView = field
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            done(name.isEmpty ? nil : name)
        }
    }

    // AppKit offers key events to performKeyEquivalent before keyDown and
    // swallows the ones it has a use for (ctrl+tab = key-view loop,
    // ctrl+return = default button, ctrl+/ = nothing). Claim them so the
    // terminal sees them. Mirrors Ghostty's macOS SurfaceView.
    //   ctrl+/  -> ^_      ctrl+return -> \r (verbatim, mods kept)
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, focusedHost != nil else { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let text: String

        switch event.charactersIgnoringModifiers {
        case "\r":
            guard mods.contains(.control) else { return false }
            text = "\r"
        case "/":
            guard mods.contains(.control),
                  mods.isDisjoint(with: [.shift, .command, .option]) else { return false }
            text = "_"
        default:
            // Menu key equivalents (cmd+q) must still run, so decline the
            // first offer; AppKit re-sends unclaimed events to keyDown path
            // via a second performKeyEquivalent with the same timestamp.
            guard event.timestamp != 0,
                  !mods.isDisjoint(with: [.command, .control]) else {
                lastEquivTime = nil
                return false
            }
            guard lastEquivTime == event.timestamp else {
                lastEquivTime = event.timestamp
                return false
            }
            lastEquivTime = nil
            text = event.characters ?? ""
        }

        guard let ev = NSEvent.keyEvent(
            with: .keyDown,
            location: event.locationInWindow,
            modifierFlags: event.modifierFlags,
            timestamp: event.timestamp,
            windowNumber: event.windowNumber,
            context: nil,
            characters: text,
            charactersIgnoringModifiers: text,
            isARepeat: event.isARepeat,
            keyCode: event.keyCode) else { return false }

        keyDown(with: ev)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        relinkHovered(event)
        guard let host = focusedHost else {
            super.flagsChanged(with: event)
            return
        }
        let mods = GhosttyMods(event.modifierFlags)
        let mod: UInt32
        switch event.keyCode {
        case 0x38, 0x3C: mod = GHOSTTY_MODS_SHIFT.rawValue
        case 0x3B, 0x3E: mod = GHOSTTY_MODS_CTRL.rawValue
        case 0x3A, 0x3D: mod = GHOSTTY_MODS_ALT.rawValue
        case 0x37, 0x36: mod = GHOSTTY_MODS_SUPER.rawValue
        default: return
        }
        let action: ghostty_input_action_e =
            mods.rawValue & mod != 0 ? GHOSTTY_ACTION_PRESS : GHOSTTY_ACTION_RELEASE
        _ = keyAction(action, event: event, translationEvent: nil, to: host)
    }

    // Route a key event through the text input system first (so dead keys
    // and IMEs see it), then encode both the raw key and any committed text
    // to ghostty. Mirrors Ghostty's macOS SurfaceView.keyDown.
    private func handleKey(_ event: NSEvent, to host: SurfaceHost) {
        guard let surface = host.surfaceIfOpen() else { return }

        // Translate the mods to honor configs such as option-as-alt.
        let translated = ghostty_surface_key_translation_mods(
            surface, GhosttyMods(event.modifierFlags)).rawValue
        var translationMods = event.modifierFlags
        for (flag, mask) in [(NSEvent.ModifierFlags.shift, GHOSTTY_MODS_SHIFT.rawValue),
                             (.control, GHOSTTY_MODS_CTRL.rawValue),
                             (.option, GHOSTTY_MODS_ALT.rawValue),
                             (.command, GHOSTTY_MODS_SUPER.rawValue)] {
            if translated & mask != 0 {
                translationMods.insert(flag)
            } else {
                translationMods.remove(flag)
            }
        }

        // IMPORTANT: reuse the original event when the mods match. AppKit
        // keys off event object equality for Korean input to work.
        let translationEvent: NSEvent
        if translationMods == event.modifierFlags {
            translationEvent = event
        } else {
            translationEvent = NSEvent.keyEvent(
                with: event.type,
                location: event.locationInWindow,
                modifierFlags: translationMods,
                timestamp: event.timestamp,
                windowNumber: event.windowNumber,
                context: nil,
                characters: event.characters(byApplyingModifiers: translationMods) ?? "",
                charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                isARepeat: event.isARepeat,
                keyCode: event.keyCode
            ) ?? event
        }

        let action: ghostty_input_action_e =
            event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS

        // interpretKeyEvents feeds the event to the active input method,
        // which calls back into insertText/setMarkedText.
        keyTextAccumulator = []
        defer { keyTextAccumulator = nil }
        let markedTextBefore = markedText.length > 0

        // If the layout changes while handling this event, an input method
        // grabbed it and we do nothing.
        let keyboardIdBefore = markedTextBefore ? nil : KeyboardLayout.id

        interpretKeyEvents([translationEvent])

        if !markedTextBefore, keyboardIdBefore != KeyboardLayout.id { return }

        // Push the preedit the IME left behind to the surface, which
        // renders the in-progress composition inline at the cursor.
        syncPreedit(clearIfNeeded: markedTextBefore)

        // Composing if preedit exists now or existed before: the key press
        // itself belongs to the IME. Example: Japanese composing, then
        // backspace or ctrl+h should only cancel the composition, not
        // delete previously committed input.
        let composing = markedText.length > 0 || markedTextBefore

        if markedTextBefore, let list = keyTextAccumulator, !list.isEmpty {
            // The IME committed (part of) the preedit while handling this
            // key. Send the committed text on its own, then replay only
            // keys that still affect the terminal after committing.
            for text in list {
                if Self.shouldSuppressComposingControlInput(text, composing: composing) {
                    continue
                }
                _ = committedTextAction(action, text: text, to: host)
            }
            if Self.shouldReplayCommittedPreeditKey(translationEvent) {
                _ = keyAction(action, event: event,
                              translationEvent: translationEvent,
                              composing: false, to: host)
            }
            return
        }

        if let list = keyTextAccumulator, !list.isEmpty {
            // The IME committed text for this key; encode each chunk with
            // the key event so programs treat it as typed input.
            for text in list {
                if Self.shouldSuppressComposingControlInput(text, composing: composing) {
                    continue
                }
                _ = keyAction(action, event: event,
                              translationEvent: translationEvent,
                              text: text, to: host)
            }
        } else {
            // Raw control characters arriving during composition belong to
            // the IME, not the terminal.
            if Self.shouldSuppressComposingControlInput(event.characters,
                                                        composing: composing) {
                return
            }

            // Normal key event: ghostty encodes from the keycode.
            _ = keyAction(action, event: event,
                          translationEvent: translationEvent,
                          text: Self.ghosttyCharacters(translationEvent),
                          composing: composing, to: host)
        }
    }

    // Encode a key event (with optional text) to the surface.
    private func keyAction(_ action: ghostty_input_action_e,
                           event: NSEvent,
                           translationEvent: NSEvent?,
                           text: String? = nil,
                           composing: Bool = false,
                           to host: SurfaceHost) -> Bool {
        var ev = Self.ghosttyKeyEvent(event, action,
                                      translationMods: translationEvent?.modifierFlags)
        ev.composing = composing
        if let text = text?.keyEventText {
            return text.withCString { ptr in
                ev.text = UnsafePointer(ptr)
                return host.key(ev)
            }
        }
        return host.key(ev)
    }

    // Committed IME text outside a key event (dictation, etc.): a
    // text-only key event with no key or mods.
    private func committedTextAction(_ action: ghostty_input_action_e,
                                     text: String, to host: SurfaceHost) -> Bool {
        var ev = ghostty_input_key_s()
        ev.action = action
        ev.keycode = 0
        ev.text = nil
        ev.composing = false
        ev.mods = GHOSTTY_MODS_NONE
        ev.consumed_mods = GHOSTTY_MODS_NONE
        ev.unshifted_codepoint = 0
        return text.withCString { ptr in
            ev.text = UnsafePointer(ptr)
            return host.key(ev)
        }
    }

    // NSEvent -> ghostty key event, mirrors Ghostty's own macOS conversion.
    private static func ghosttyKeyEvent(_ event: NSEvent, _ action: ghostty_input_action_e,
                                        translationMods: NSEvent.ModifierFlags?)
        -> ghostty_input_key_s {
        var ev = ghostty_input_key_s()
        ev.action = action
        ev.keycode = UInt32(event.keyCode)
        ev.text = nil
        ev.composing = false
        ev.mods = GhosttyMods(event.modifierFlags)
        // control/command never contribute to text translation.
        ev.consumed_mods = GhosttyMods(
            (translationMods ?? event.modifierFlags).subtracting([.control, .command]))
        ev.unshifted_codepoint = 0
        if event.type == .keyDown || event.type == .keyUp,
           let chars = event.characters(byApplyingModifiers: []),
           let cp = chars.unicodeScalars.first {
            ev.unshifted_codepoint = cp.value
        }
        return ev
    }

    // event.characters filtered for ghostty key events: control characters
    // are re-derived without control (ghostty encodes control keys itself,
    // from the key enum), and PUA function-key values are dropped.
    private static func ghosttyCharacters(_ event: NSEvent) -> String? {
        guard let chars = event.characters else { return nil }
        if chars.count == 1, let scalar = chars.unicodeScalars.first {
            if scalar.value < 0x20 {
                return event.characters(byApplyingModifiers:
                    event.modifierFlags.subtracting(.control))
            }
            if scalar.value >= 0xF700 && scalar.value <= 0xF8FF {
                return nil
            }
        }
        return chars
    }

    // True when `text` is a single C0 control character arriving while the
    // IME is composing; such input belongs to the IME, not the terminal.
    private static func shouldSuppressComposingControlInput(_ text: String?,
                                                            composing: Bool) -> Bool {
        guard composing, let text else { return false }
        let scalars = text.unicodeScalars
        guard let scalar = scalars.first,
              scalars.index(after: scalars.startIndex) == scalars.endIndex else {
            return false
        }
        return scalar.value < 0x20
    }

    // After an IME commits preedit while handling a key, replay only keys
    // that still affect the terminal (arrows). Plain left-arrow is excluded:
    // AppKit already leaves the caret in place after Korean IMEs commit.
    private static func shouldReplayCommittedPreeditKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 124, 125, 126: return true // right, down, up
        case 123: // left
            return !event.modifierFlags.isDisjoint(
                with: [.shift, .control, .option, .command])
        default: return false
        }
    }

    private func pasteIntoFocused() {
        guard let host = focusedHost else { return }
        pasteClipboard(into: host)
    }

    private func copyFromFocused() {
        guard let host = focusedHost else { return }
        if let selection = host.copySelection() {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(selection, forType: .string)
            return
        }
        // No selection: cmd+c acts like ^C.
        var ev = ghostty_input_key_s()
        ev.action = GHOSTTY_ACTION_PRESS
        ev.mods = GHOSTTY_MODS_CTRL
        let c = strdup("\u{03}")
        if let c { ev.text = UnsafePointer(c) }
        defer { free(c) }
        _ = host.key(ev)
    }

    // Push the current preedit (or clear it) to the focused surface so the
    // in-progress composition renders inline at the cursor.
    private func syncPreedit(clearIfNeeded: Bool = true) {
        guard let host = markedHost ?? focusedHost,
              let surface = host.surfaceIfOpen() else { return }
        if markedText.length > 0 {
            let str = markedText.string
            let len = str.utf8CString.count
            if len > 0 {
                str.withCString { ptr in
                    // Subtract 1 for the null terminator.
                    ghostty_surface_preedit(surface, ptr, UInt(len - 1))
                }
            }
        } else if clearIfNeeded {
            ghostty_surface_preedit(surface, nil, 0)
        }
    }

    // Swallow unhandled input-context commands so interpretKeyEvents
    // doesn't fall through to a system NSBeep.
    override func doCommand(by selector: Selector) {}

    // MARK: Pane lifecycle

    // A directional split joins the active work. Ordinary ⌘T uses the
    // same spatial, host and cwd defaults but starts an independent task.
    private func newPane(direction: GCTNewWindowDirection? = nil) {
        let parent = direction == nil ? nil : focusedID
        let host = focusedID.flatMap { panes[$0] }.flatMap(peerHost(of:))
        let cwd = focusedCwd(onPeer: host)
        let inheritGroup = parent.flatMap { groupOf($0) }
        // Translate the canvas group id to the one the daemon knows
        // (nil = no join).
        let remoteJoin = inheritGroup.flatMap { hub.remoteGroupID($0, owner: session) }
        let r = newPaneRect(direction: direction, ignoringGroup: inheritGroup)
        askPane(CreatePane(
            rect: Rect(x: r.minX, y: r.minY, w: r.width, h: r.height),
            cwd: cwd,
            allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap(),
            joinGroup: remoteJoin, joinDirection: direction?.rawValue,
            parent: parent, host: host), owner: session)
    }

    // Drag-to-create: open a pane at the drawn rect (already snapped).
    // Same overlap/group rules as "New pane here", same cwd inheritance.
    func createPane(at rect: NSRect) {
        let cwd = focusedCwd(onPeer: nil)
        var r = rect
        let obstacles = GroupLayout.creationObstacles(
            paneRects: paneRects(),
            groups: groupMetas,
            allowOverlap: GCTConfig.current.allowWindowOverlap,
            floating: floatingPanes())
        if !GCTConfig.current.allowWindowOverlap || !obstacles.isEmpty {
            r = NSRectOverlap.to(gapResolve(NSRectOverlap.from(r),
                                            obstacles: obstacles))
        }
        askPane(CreatePane(
            rect: Rect(x: r.minX, y: r.minY, w: r.width, h: r.height),
            cwd: cwd,
            allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()), owner: session)
    }

    // New-pane placement: flush against the focused pane on the given
    // side (cmd+t passes the configured direction; open-new-window-*
    // passes its fixed side), sized per config (focused pane's size, a
    // fixed grid, or a standard 80x24 terminal when nothing is focused).
    // With overlap disallowed the rect is pushed clear of every other pane.
    func newPaneRect(direction: GCTNewWindowDirection? = nil,
                     ignoringGroup: GroupID? = nil) -> NSRect {
        let cfg = GCTConfig.current
        let dir = direction ?? cfg.newWindowDirection
        let focused = focusedID.flatMap { panes[$0] }

        // Provisional until replaced below; also the virgin-canvas
        // fallback (no surface yet to measure cells from — the grid fixup
        // corrects it once one exists).
        var size = NSSize(width: 900, height: 560)
        var grid: (cols: Int, rows: Int)?
        switch cfg.newWindowDim {
        case .fixed(let cols, let rows):
            grid = (cols, rows)
        case .follows:
            if let f = focused?.frame {
                size = f.size
            } else {
                grid = (80, 24)  // standard terminal size
            }
        }
        if let grid, let measured = frameForGrid(grid.cols, grid.rows) {
            size = measured
        } else if let grid {
            pendingGridFixup = grid
        }

        let origin: CGPoint
        if let f = focused?.frame {
            switch dir {
            case .right: origin = CGPoint(x: f.maxX, y: f.minY)
            case .left:  origin = CGPoint(x: f.minX - size.width, y: f.minY)
            case .above: origin = CGPoint(x: f.minX, y: f.maxY)
            case .below: origin = CGPoint(x: f.minX, y: f.minY - size.height)
            }
        } else {
            origin = .zero
        }

        var rect = NSRect(origin: origin, size: size)
        // Group bounds always block new panes, even when overlap is
        // allowed; pane frames follow the overlap policy. Floating
        // panes never block. A group-inheriting split ignores its OWN
        // group's bounds (flush sibling lands inside them) — foreign
        // groups still block, and the daemon admits on arrival.
        var obstacles = GroupLayout.creationObstacles(
            paneRects: paneRects(),
            groups: groupMetas,
            allowOverlap: cfg.allowWindowOverlap,
            floating: floatingPanes())
        if let own = ignoringGroup,
           let b = GroupLayout.bounds(groups: groupMetas, panes: paneRects())[own] {
            obstacles.removeAll { $0 == b }
        }
        if !cfg.allowWindowOverlap || !obstacles.isEmpty {
            if cfg.allowWindowOverlap {
                let clean = gapResolve(NSRectOverlap.from(rect),
                                       obstacles: obstacles)
                rect = NSRectOverlap.to(clean)
            } else {
                let (axis, sign): (Overlap.Axis, Int) = switch dir {
                case .right: (.horizontal, 1)
                case .left: (.horizontal, -1)
                case .above: (.vertical, 1)
                case .below: (.vertical, -1)
                }
                // Directional placement, then full resolve so group
                // bounds (not just pane frames) also hold.
                var placed = Overlap.resolve(NSRectOverlap.from(rect), direction: sign,
                    axis: axis, obstacles: paneRects().filter { !floatingPanes().contains($0.key) }.map(\.value))
                placed = gapResolve(placed, obstacles: obstacles)
                rect = NSRectOverlap.to(placed)
            }
        }
        return rect
    }

    // Frame size for a cols x rows grid, from measured cell metrics.
    // Includes titlebar + side/bottom border so grid panes open at the
    // requested terminal size.
    private func frameForGrid(_ cols: Int, _ rows: Int) -> NSSize? {
        guard let cell = cellSize else { return nil }
        let bw = GCTTheme.current.borderWidth
        return NSSize(width: CGFloat(cols) * cell.width + bw * 2,
                      height: CGFloat(rows) * cell.height + PaneView.titleBarHeight + bw)
    }

    func closePane(_ id: PaneID) {
        hub.closePane(id)
    }

    func renamePane(_ id: PaneID) {
        guard let pane = panes[id], let window else { return }
        let alert = NSAlert()
        alert.messageText = "Rename pane"
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = pane.meta.name ?? ""
        alert.accessoryView = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            self.hub.renamePane(RenamePane(id: id, name: name.isEmpty ? nil : name))
        }
    }

    func removePane(_ id: PaneID) {
        programStatus.remove(id)
        arrange.forget(id)
        notices.forget(id)
        autoNameRefresh.schedule()
        if let gone = hud.pane(id) {
            if markedHost === gone.host { dropComposition() }
            tearDownHud(gone)
            return
        }
        guard let pane = panes[id] else { return }
        if markedHost === pane.host { dropComposition() }
        pane.host?.close()
        pane.removeFromSuperview()
        panes.removeValue(forKey: id)
        paneRecency.forget(id)
        NotificationCenter.default.post(name: .gctBarChanged, object: nil)
        zOrder.removeAll { $0 == id }
        selectedIDs.remove(id)
        commandGroups.forget(id)
        // A dead pane never reports .arrow: drop its hover and hand here.
        if hoverID == id {
            hoverID = nil
        }
        if linkPane == id {
            linkPane = nil
            NSCursor.arrow.set()
        }
        if zoomSavedPane == id { zoomSavedFrame = nil; zoomSavedCam = nil; zoomSavedPane = nil }
        if focusedID == id {
            focusedID = nil
            // Focus falls to the top pane; the camera goes with it.
            // A session swap clears panes behind the fade: no glide there.
            if let last = zOrder.last {
                focusPane(last)
                if !switchingSession, cur === viewedCanvas { followFocus(last) }
            }
        }
        refreshGroupViews()
        refreshEmptyHint()
    }

    enum PaneFocus { case focus, keep }

    func makePaneView(_ meta: PaneMeta, focus: PaneFocus = .focus) {
        guard panes[meta.id] == nil, hud.pane(meta.id) == nil else { return }
        let pane = PaneView(meta: meta)
        // A HUD's frame lands first: its surface is sized from it.
        if let place = meta.hud { hud.seat(pane, at: place) }
        let scale = window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 2
        // cmd-+/- zoom lives per-surface: new panes inherit the focused
        // pane's size (0 = config default when window-inherit-font-size
        // is off or nothing is focused).
        let fontSize: Float = focusedID.flatMap { panes[$0]?.host?.surfaceIfOpen() }
            .map { ghostty_surface_inherited_config($0, GHOSTTY_SURFACE_CONTEXT_WINDOW).font_size } ?? 0
        let host = SurfaceHost(paneID: meta.id, hostView: pane.surfaceHostView,
                               scale: scale, app: ghosttyApp!.app,
                               delegate: self, fontSize: fontSize)
        host.connSend = { [weak self] id, data in
            self?.hub.sendInput(id, data)
        }
        // Keystrokes mean the user has seen any done/error report. Only
        // real input counts: terminal auto-replies (focus, DSR) go through
        // connSend and must not clear it.
        host.userInput = { [weak self] id in
            self?.arrange.noteInput(id)
            self?.clearNotice(id)
            guard let self, self.programStatus.noteInput(id) else { return }
            self.anyPane(id)?.programStatus = self.programStatus.summary(for: id)
        }
        pane.install(host: host)
        // Born at ghostty's default pixel size (~49 cols), which the resize
        // callback would send to the pty before the real size lands: btop
        // starts on that. Size it now, so the first report is the real grid.
        pane.syncSurfaceSize()
        // Reports may have landed before this view existed (attach/restore).
        pane.programStatus = programStatus.summary(for: meta.id)
        refreshCellMetrics(host)
        if meta.hud != nil {
            finishHud(pane)
            return
        }
        applyPendingGridFixup(pane)
        panes[meta.id] = pane
        zOrder.append(meta.id)
        worldView.addSubview(pane)
        // Created or restored under the floor (gctd open size=120,30).
        floorPane(meta.id)
        if cur !== viewedCanvas {
            pane.isHidden = true
            host.setOcclusion(false)
        }
        refreshGroupViews()
        autoNameRefresh.schedule()
        cur.welcomed = true
        refreshEmptyHint()

        // Attach after the surface exists; the daemon answers with the
        // scrollback ring, then live output.
        hub.attachPane(AttachPane(id: meta.id, cols: 80, rows: 24))
        if focus == .focus { focusPane(meta.id) }

        // One layout pass later, push the real pixel size.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.panes[meta.id]?.syncSurfaceSize()
            self?.refreshOcclusion()
            // Born at backing scale: match the current camera.
            self?.scheduleRenderZoom()
        }
    }

    // All panes share the ghostty app config, so any open surface yields
    // the same cell metrics; keep the latest measurement.
    private func refreshCellMetrics(_ host: SurfaceHost) {
        guard let m = host.surfaceMetrics() else { return }
        let size = CGSize(width: m.cellWidth, height: m.cellHeight)
        guard size != cellSize else { return }

        // The daemon floors panes and the CLI sizes them by it.
        cellSize = size
        for owner in hub.owners() {
            hub.setLayoutPolicy(layoutPolicy(), owner: owner)
        }
    }

    // A grid-sized pane created on an empty canvas got a provisional
    // frame (no surface existed to measure cell size). Its surface now
    // exists: correct the frame and persist the fixed rect.
    private func applyPendingGridFixup(_ pane: PaneView) {
        guard let grid = pendingGridFixup, let cell = cellSize else { return }
        pendingGridFixup = nil
        let bw = GCTTheme.current.borderWidth
        let target = NSSize(width: CGFloat(grid.cols) * cell.width + bw * 2,
                            height: CGFloat(grid.rows) * cell.height
                                + PaneView.titleBarHeight + bw)
        guard abs(pane.frame.width - target.width) > 0.5
                || abs(pane.frame.height - target.height) > 0.5 else { return }
        let rect = NSRect(origin: pane.frame.origin, size: target)
        pane.setRect(rect, notifySurface: false)
        hub.movePane(MovePane(id: pane.id,
                                rect: Rect(x: rect.minX, y: rect.minY,
                                           w: rect.width, h: rect.height),
                                allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()))
        refreshOcclusion()
    }

    // Cells plus the chrome around them, as the daemon and CLI see it.
    // Nil until a surface exists to measure.
    private var measuredCells: CellMetrics? {
        guard let cell = cellSize else { return nil }

        let bw = Double(GCTTheme.current.borderWidth)
        return CellMetrics(cellW: cell.width, cellH: cell.height,
                           chromeW: bw * 2, chromeH: Double(PaneView.titleBarHeight) + bw)
    }

    private var cells: CellMetrics { measuredCells ?? .fallback }

    // Smallest pane, however it got its size: drawn, dragged, keyed, or
    // asked for (gctd open/move, lua, restore). Agents pass size=120,30
    // meaning cols,rows and got 120x30pt: all titlebar, zero rows.
    private var minPaneSize: NSSize {
        let f = cells.floor
        return NSSize(width: f.w, height: f.h)
    }

    // Grows a pane the daemon reports below minPaneSize and persists it.
    // The canvas floors it, not the daemon: only here are cells known.
    // HUDs never land in `panes`, so they keep their small screen size.
    func floorPane(_ id: PaneID) {
        guard let pane = panes[id] else { return }

        let floor = minPaneSize
        let f = worldFrame(pane)
        guard f.width < floor.width || f.height < floor.height else { return }

        let to = Rect(x: f.minX, y: f.minY,
                      w: max(f.width, floor.width), h: max(f.height, floor.height))
        glidePanes([PaneRect(id: id, rect: to)])
        hub.movePane(MovePane(id: id, rect: to,
                              allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()))
    }

    // Loaded layouts can overlap (saved while overlap was allowed): push
    // each pane out of the ones before it, oldest first, and persist the
    // corrections. Group bounds always block non-members (even when
    // overlap stays allowed); members untangle within their own group.
    func untangleLoadedPanes() {
        // settled tracks placed frames WITH their pane ids, so grouped
        // members resolve against their group's (fresh) bounds instead of
        // double-counting member frames (see moveObstacles).
        var settled = [(PaneID, NSRect)]()
        let floating = floatingPanes()
        for id in zOrder {
            guard let pane = panes[id] else { continue }
            var rect = worldFrame(pane)
            // Floating panes stay where the daemon persisted them.
            if floating.contains(id) { settled.append((id, rect)); continue }
            // Fresh bounds every pane: earlier placements shift them.
            let live = GroupLayout.bounds(groups: groupMetas, panes: paneRects())
            let memberOf: Set<GroupID> = groupOf(id).map { Set([$0]) } ?? []
            var foreignMembers = Set<PaneID>()
            var obstacles = [Rect]()
            for (gid, b) in live where !memberOf.contains(gid) {
                obstacles.append(b)
                foreignMembers.formUnion(groupMetas[gid]?.members ?? [])
            }
            for (sid, srect) in settled
                where sid != id && !foreignMembers.contains(sid)
                    && !floating.contains(sid) {
                obstacles.append(NSRectOverlap.from(srect))
            }
            if !obstacles.isEmpty {
                let before = rect
                let clean = gapResolve(NSRectOverlap.from(rect),
                                       obstacles: obstacles)
                rect = NSRectOverlap.to(clean)
                if rect != before {
                    glidePanes([PaneRect(id: id, rect: clean)])
                    hub.movePane(MovePane(
                        id: id, rect: clean,
                        allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()))
                }
            }
            settled.append((id, rect))
        }
        refreshGroupViews()
        refreshOcclusion()
    }
    // MARK: Keyboard resize

    // Directional resize (grow/shrink-window-*): moves ONE edge of the
    // focused pane by one step (cell when measurable, else
    // resize-step-points), opposite edge anchored. Grow shoves blockers
    // out of the way along that axis (chained) when overlap is
    // disallowed; shrink never moves others. Minimum minPaneSize, same as
    // mouse resize. Persists every touched pane via movePane; the
    // focused pane's PTY reflows via setRect(notifySurface:).
    func resizeFocused(edge: GCTNewWindowDirection, grow: Bool) {
        guard let id = focusedID, let pane = panes[id] else { return }
        let cfg = GCTConfig.current
        // Key repeat lands mid-glide: step from where it's headed.
        let f = worldFrame(pane)
        let step: CGFloat = {
            if let cell = cellSize, cell.width > 0, cell.height > 0 {
                let base = edge == .left || edge == .right
                    ? cell.width : cell.height
                return base * CGFloat(cfg.resizeStepCells)
            }
            return cfg.resizeStepPoints
        }()
        let minW = minPaneSize.width, minH = minPaneSize.height
        var rect = f
        switch (edge, grow) {
        case (.right, true): rect.size.width = f.width + step
        case (.right, false): rect.size.width = max(minW, f.width - step)
        case (.left, true):
            rect.origin.x = f.minX - step
            rect.size.width = f.width + step
        case (.left, false):
            let w = max(minW, f.width - step)
            rect.origin.x = f.maxX - w
            rect.size.width = w
        case (.above, true): rect.size.height = f.height + step
        case (.above, false): rect.size.height = max(minH, f.height - step)
        case (.below, true):
            rect.origin.y = f.minY - step
            rect.size.height = f.height + step
        case (.below, false):
            let h = max(minH, f.height - step)
            rect.origin.y = f.maxY - h
            rect.size.height = h
        }
        guard rect != f else { return }
        let memberOf: Set<GroupID> = groupOf(id).map { Set([$0]) } ?? []
        if grow, !cfg.allowWindowOverlap {
            let (axis, sign): (Overlap.Axis, Int) = switch edge {
            case .right: (.horizontal, 1)
            case .left: (.horizontal, -1)
            case .above: (.vertical, 1)
            case .below: (.vertical, -1)
            }
            shoveForGrow(candidate: NSRectOverlap.from(rect),
                         moving: id, axis: axis, sign: sign)
        } else if !cfg.allowWindowOverlap || groupOf(id) != nil {
            // Shrink (and any grouped grow with overlap allowed): clamp
            // against the shared policy. Group bounds always block;
            // members additionally avoid loose panes.
            let obstacles = GroupLayout.moveObstacles(
                moving: id, memberOf: memberOf, panes: paneRects(),
                groups: groupMetas, allowOverlap: cfg.allowWindowOverlap,
                floating: floatingPanes())
            if !cfg.allowWindowOverlap || !obstacles.isEmpty {
                let clean = Overlap.clampResize(
                    NSRectOverlap.from(rect),
                    original: NSRectOverlap.from(f),
                    edges: Overlap.Edges(
                        w: edge == .left, e: edge == .right,
                        s: edge == .below, n: edge == .above),
                    obstacles: obstacles, gap: Double(cfg.windowGap))
                rect = NSRectOverlap.to(clean)
                guard rect != f else { return }
            }
            // Members: foreigners in the grown path shove aside along the
            // resize axis (persisted immediately). Unresolvable → hold.
            if let memberOf = groupOf(id) {
                let ax: (Overlap.Axis, Int) = switch edge {
                case .right: (.horizontal, 1)
                case .left: (.horizontal, -1)
                case .above: (.vertical, 1)
                case .below: (.vertical, -1)
                }
                let ok = shoveForeignForMember(
                    id: id, memberOf: memberOf,
                    candidate: NSRectOverlap.from(rect), from: f,
                    axis: ax)
                guard ok else { return }
            }
        }
        let to = NSRectOverlap.from(rect)
        glidePanes([PaneRect(id: id, rect: to)])
        hub.movePane(MovePane(id: id, rect: to,
            allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()))
        followResize(id)
    }

    // Keyboard grow-shove along one axis: push blockers out of the way.
    // Foreign groups move as RIGID BLOCKS (every member by the same
    // delta); lone panes move individually. Every touched pane persists
    // via movePane (notifySurface false — size unchanged).
    private func shoveForGrow(candidate: Rect, moving: PaneID,
                              axis: Overlap.Axis, sign: Int) {
        let memberOf: Set<GroupID> = groupOf(moving).map { Set([$0]) } ?? []
        let rects = paneRects()
        // Push grown bounds (padding counts as exclusion), not just the
        // member frame.
        let grown: Rect
        if let memberOf = groupOf(moving),
           let g = GroupLayout.grownRect(moving: moving, memberOf: memberOf,
                                         candidate: candidate,
                                         panes: rects, groups: groupMetas) {
            grown = g
        } else {
            grown = candidate
        }
        let moves = GroupLayout.shoveAside(
            grown: grown, moving: moving, memberOf: memberOf,
            panes: rects, groups: groupMetas,
            axis: axis, sign: sign,
            allowOverlap: GCTConfig.current.allowWindowOverlap,
            floating: floatingPanes(), gap: currentGap())
        for (pid, r) in moves {
            guard let pane = panes[pid], pane.id != moving,
                  NSRectOverlap.to(r) != worldFrame(pane) else { continue }
            glidePanes([PaneRect(id: pid, rect: r)])
            hub.movePane(MovePane(id: pid, rect: r,
                    allowOverlap: GCTConfig.current.allowWindowOverlap, gap: currentGap()))
        }
    }

    // MARK: Camera actions

    // Directional focus move (cmd+h/j/k/l): focus the nearest pane in
    // the given direction from the focused pane (see FocusTrail: only
    // panes overlapping on the perpendicular axis count, nearest gap
    // wins, and the opposite key returns where you came from).
    // Camera: zoom-to-fit when camera-fits-focus-move, else recenter at
    // the current scale when camera-follows-focus-move.
    func moveFocus(_ dir: GCTNewWindowDirection) {
        guard let focused = focusedID.flatMap({ panes[$0] }) else { return }
        let mode: FocusTrail.Mode = GCTConfig.current.focusMoveMemory ? .remembered : .geometric
        let rects = panes.mapValues { $0.frame }
        guard let target = focusTrail.next(dir, from: focused.id, rects: rects, mode: mode) else { return }
        focusPane(target)
        followFocus(target)
    }

    // Camera response to a keyboard/switcher/scripted/new-pane focus
    // move: zoom-fit when camera-fits-focus-move, else recenter at the
    // current scale when camera-follows-focus-move, else stay put.
    func followFocus(_ id: PaneID) {
        let cfg = GCTConfig.current
        if cfg.cameraFitsFocusMove {
            zoomToPane(id)
        } else if cfg.cameraFollowsFocusMove {
            centerOnPane(id)
        }
    }

    // Camera response to a mouse click that moved focus (config
    // camera-on-focus-click).
    private func followClick(_ id: PaneID) {
        switch GCTConfig.current.cameraOnFocusClick {
        case .none: break
        case .center: centerOnPane(id)
        case .fit: zoomToPane(id)
        }
    }

    // Camera response to a keyboard resize step: zoom-fit the new size
    // when camera-fits-resize. Mouse resizes never move the camera.
    private func followResize(_ id: PaneID) {
        guard GCTConfig.current.cameraFitsResize, !isPaneZoomed else { return }
        zoomToPane(id)
    }

    // Camera-only zoom into the focused pane (camera-zoom-pane): the
    // pane nearly fills the viewport, capped by zoom-max. Unlike
    // zoom-pane the pane keeps its size and the camera moves.
    func cameraZoomFocused() {
        guard let id = focusedID else { return }
        zoomToPane(id)
    }

    // Own create requests awaiting their paneCreated echo. The daemon
    // broadcasts every new pane to every client; this tells ours from an
    // agent's or another client's. Keyed by owner so an agent pane on
    // another host can't consume our ask. Stale asks (refused) expire.
    private static let ownPaneAskTTL: TimeInterval = 5
    private static let fitMargin: CGFloat = 0.96
    private static let fitAllMargin: CGFloat = 0.92
    private var ownPaneAsks = [(owner: String, at: Date)]()

    func askPane(_ req: CreatePane, owner: String) {
        ownPaneAsks.append((owner, Date()))
        hub.createPane(req, owner: owner)
    }

    func takeOwnPaneAsk(owner: String) -> Bool {
        let cutoff = Date().addingTimeInterval(-Self.ownPaneAskTTL)
        ownPaneAsks.removeAll { $0.at < cutoff }
        guard let i = ownPaneAsks.firstIndex(where: { $0.owner == owner }) else { return false }
        ownPaneAsks.remove(at: i)
        return true
    }

    // Recenter the camera on a pane without changing the zoom. Targets the
    // viewport (window minus the status bar): a bottom bar shifts the
    // center up so the pane never hides under it.
    func centerOnPane(_ id: PaneID) {
        guard let pane = panes[id] else { return }
        // Where it lands: the camera meets a gliding pane there.
        let r = landingFrame(pane)
        let target = fitRect(for: CGSize(width: r.width * camera.scale,
                                         height: r.height * camera.scale))
        animateCamera(to: Camera(
            offset: CGPoint(x: target.midX - r.midX * camera.scale,
                            y: target.midY - r.midY * camera.scale),
            scale: camera.scale))
    }

    func zoomToPane(_ id: PaneID, margin: CGFloat = CanvasView.fitMargin) {
        guard let pane = panes[id] else { return }
        // Where it lands: the camera meets a gliding pane there.
        let r = landingFrame(pane)
        let target = fitRect(for: CGSize(width: r.width * camera.scale,
                                         height: r.height * camera.scale))
        let fit = max(min(margin * target.width / r.width,
                      margin * target.height / r.height,
                      Camera.maxScale),
                      Camera.minScale)
        animateCamera(to: Camera(
            offset: CGPoint(x: target.midX - r.midX * fit,
                            y: target.midY - r.midY * fit),
            scale: fit))
    }

    // Focus zoom: the pane fills the viewport at scale 1 (SHARP — the
    // surface reflows to full size and re-renders, no raster upscale).
    // Toggling restores the saved frame + camera. Wheel/pinch/pan hold
    // while zoomed; a focus move elsewhere exits (restores, then moves).
    func toggleZoomPane() {
        guard let id = focusedID, let pane = panes[id] else { return }
        if zoomSavedPane == id {
            exitZoomRestore()
        } else {
            if zoomSavedPane != nil { exitZoomRestore() }
            enterZoomFullscreen(id)
        }
    }
    private func enterZoomFullscreen(_ id: PaneID) {
        guard let pane = panes[id] else { return }
        zoomSavedFrame = pane.frame
        zoomSavedCam = camera
        zoomSavedPane = id
        // Camera to scale 1 first (no animation — the pane covers all),
        // then grow the pane to the viewport: syncSurfaceSize reflows
        // the PTY + re-renders the grid sharp at full size.
        camera = Camera(offset: .zero, scale: 1.0)
        applyCamera()
        // Clear of a bottom bar (y-up: origin sits above it); a top bar
        // is already excluded by viewportSize at origin 0.
        let barH = statusBar?.superview != nil ? statusBar?.barHeight ?? 0 : 0
        let originY = GCTConfig.current.statusbarPosition == .bottom ? barH : 0
        var r = NSRect(origin: CGPoint(x: 0, y: originY), size: viewportSize)
        r = freeRect(in: r, for: r.size, kind: .zoom)
        // Drop any vector-zoom scale first (grid held): the reflow below
        // would otherwise run at camera-zoom scale, e.g. cols / 2 at 2x.
        pane.syncRenderZoom(camera: 1)
        pane.setZoomFrame(r)
        pane.isZoomed = true
        bringToFront(id)
        refreshOcclusion()
        // Local-only: the daemon keeps the real rect so a crash or second
        // client never sees (or saves) the fullscreen frame.
    }
    // Restore the saved frame + camera. Returns false when not zoomed.
    @discardableResult
    private func exitZoomRestore() -> Bool {
        guard let id = zoomSavedPane, let pane = panes[id],
              let frame = zoomSavedFrame, let cam = zoomSavedCam else {
            zoomSavedFrame = nil; zoomSavedCam = nil; zoomSavedPane = nil
            return false
        }
        zoomSavedFrame = nil; zoomSavedCam = nil; zoomSavedPane = nil
        pane.isZoomed = false
        camera = cam
        applyCamera()
        pane.setRect(frame, notifySurface: true)
        refreshOcclusion()
        return true
    }

    // fit-all exits a pane zoom first: restoring then fitting would flash
    // two animations; clear and fit once instead.
    func exitZoomThenFit() {
        _ = exitZoomRestore()
        fitAll()
    }

    // `only` narrows the fit to those panes (a command group); nil = all.
    func fitAll(duration: Double? = nil, only ids: Set<PaneID>? = nil) {
        guard !zOrder.isEmpty else { return }
        let fitted = panes.filter { ids?.contains($0.key) ?? true }.map { $0.value.frame }
        guard !fitted.isEmpty else { return }
        var bbox = CGRect.null
        for frame in fitted { bbox = bbox.union(frame) }
        let target = fitRect(for: CGSize(width: bbox.width * camera.scale,
                                         height: bbox.height * camera.scale))
        let fit = max(min(target.width / bbox.width,
                      target.height / bbox.height,
                      Camera.maxScale) * Self.fitAllMargin,
                      Camera.minScale)
        var cam = Camera(
            offset: CGPoint(x: target.midX - bbox.midX * fit,
                            y: target.midY - bbox.midY * fit),
            scale: fit)

        if let packed = packedFit(of: fitted), packed.scale > cam.scale {
            cam = packed
        }
        animateCamera(to: cam, duration: duration)
    }

    // Fit-all that lets panes use the bbox's empty corners next to a PiP
    // window or HUDs, not just the strip beside them. Nil with neither.
    private func packedFit(of frames: [CGRect]) -> Camera? {
        let holes = fitObstacles(.camera)
        guard !holes.isEmpty else { return nil }

        let view = fitViewport
        let slack = (1 - Self.fitAllMargin) / 2
        let padX = view.width * slack
        let padY = view.height * slack
        let gap = min(padX, padY)

        return FitSolver.fit(frames,
                             in: view.insetBy(dx: padX, dy: padY),
                             keepOut: holes.map { $0.insetBy(dx: -gap, dy: -gap) },
                             scales: Camera.minScale...Camera.maxScale)
    }

    // (timer, from, to, start time, duration seconds)
    private var cameraAnim: (Timer, Camera, Camera, Double, Double)?
    static let cameraJumpSecs: Double = 0.01
    // Set only while a scripted action runs (gctd do .. dur=), so the
    // action's own camera move takes the script's pacing.
    private var scriptedAnimDuration: Double?

    // Duration nil = config camera-animation-duration (0.28s default).
    func animateCamera(to target: Camera, duration: Double? = nil) {
        cameraAnim?.0.invalidate()
        let from = camera
        // A jump lands this frame: through the timer it would show one
        // frame (or a few) at the old camera.
        if let duration, duration <= Self.cameraJumpSecs {
            cameraAnim = nil
            camera = from.blend(to: target, t: 1, viewport: bounds.size)
            applyCamera()
            return
        }
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            self?.stepCamera()
        }
        RunLoop.main.add(timer, forMode: .common)
        let secs = max(duration ?? scriptedAnimDuration
                       ?? GCTConfig.current.cameraAnimDuration, 0.01)
        cameraAnim = (timer, from, target, CACurrentMediaTime(), secs)
    }

    private func stepCamera() {
        guard let anim = cameraAnim else { return }
        let t = min((CACurrentMediaTime() - anim.3) / anim.4, 1)
        let ease = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
        camera = anim.1.blend(to: anim.2, t: ease, viewport: bounds.size)
        applyCamera()
        if t >= 1 {
            anim.0.invalidate()
            cameraAnim = nil
        }
    }

    // MARK: Scripted control (gctd camera / gctd do)

    func runCanvasCommand(_ cmd: CanvasCommand) {
        switch cmd.verb {
        case .camera: scriptedCamera(cmd)
        case .action: scriptedAction(cmd)
        case .font: scriptedFont(cmd)
        case .session: scriptedSession(cmd)
        case .sync: break // answered per owner, in connCanvasCommand
        case .reset: scriptedReset(cmd)
        case .theme: scriptedTheme(cmd)
        case .keymap, .press, .reply, .palette: break // answered per owner, in connCanvasCommand
        }
    }

    // gctd font: the named pane's text, else every pane's. New panes copy
    // the focused pane's size, so they follow.
    private func scriptedFont(_ cmd: CanvasCommand) {
        // Every attached session's panes, not just the one on screen.
        let all = canvases.values.flatMap { $0.panes.values }
        let targets = cmd.pane.map { id in all.filter { $0.id == id } } ?? all
        for pane in targets {
            pane.host?.adjustFont(by: cmd.fontDelta)
        }
    }

    // gctd session: same as the Session menu (attaches on demand); unknown names do nothing.
    private func scriptedSession(_ cmd: CanvasCommand) {
        guard let name = cmd.session else { return }

        openSession(name)
    }

    // Glide so the target world point sits at the viewport center:
    // pane center when given, else x/y, else the current center.
    // e.g. `gctd camera zoom=0.1 dur=4` pulls back in place over 4s.
    private func scriptedCamera(_ cmd: CanvasCommand) {
        _ = exitZoomRestore()

        let screen = viewportSize
        // Viewport center sits above a bottom bar (y-up: its strip is the
        // bottom `barH` points).
        let barH = statusBar?.superview != nil
            && GCTConfig.current.statusbarPosition == .bottom ? statusBar?.barHeight ?? 0 : 0
        let mid = CGPoint(x: screen.width / 2, y: screen.height / 2 + barH)
        var center = camera.screenToWorld(mid)
        if let id = cmd.pane, let pane = panes[id] {
            center = CGPoint(x: pane.frame.midX, y: pane.frame.midY)
        }
        center.x = cmd.x ?? center.x
        center.y = cmd.y ?? center.y
        let scale = min(max(cmd.zoom.map { CGFloat($0) } ?? camera.scale,
                            Camera.minScale), Camera.maxScale)

        animateCamera(to: Camera(
            offset: CGPoint(x: mid.x - center.x * scale, y: mid.y - center.y * scale),
            scale: scale), duration: cmd.duration)
    }

    // Same path as the keybind; the pane (if any) takes focus first.
    private func scriptedAction(_ cmd: CanvasCommand) {
        guard let raw = cmd.action, let action = GCTAction(rawValue: raw) else {
            NSLog("[gct] gctd do: unknown action \(cmd.action ?? "nil")")
            return
        }
        if let id = cmd.pane { focusPane(id) }
        scriptedAnimDuration = cmd.duration
        perform(action)
        scriptedAnimDuration = nil
    }

    // MARK: Switcher

    func toggleSwitcher() {
        dropComposition()
        if let switcher {
            switcher.dismiss()
            window?.makeFirstResponder(self)
            return
        }
        let s = SwitcherView(frame: NSRect(x: bounds.midX - 320, y: bounds.midY - 240,
                                           width: 640, height: 480))
        s.onSelect = { [weak self] session, id in
            self?.jump(to: id, in: session)
        }
        // Attaches the host first when it isn't yet.
        s.onSession = { [weak self] name in
            self?.openSession(name)
        }
        s.onConnect = { [weak self] in
            self?.connectToSession()
        }
        s.onDismiss = { [weak self] in
            self?.window?.makeFirstResponder(self)
        }
        addSubview(s)
        switcher = s
        // Auto names stand in for missing custom names (also what you filter on).
        let everywhere = sessionNames.flatMap { name in
            (canvases[name].map { Array($0.panes.values) } ?? []).map { pane -> SwitcherPane in
                var m = pane.meta
                m.name = pane.displayName
                return SwitcherPane(session: name, meta: m)
            }
        }
        s.present(sessions: switcherSessions(), panes: everywhere, used: paneRecency, current: focusedID)
        // Keep the bar on its own topmost layer, above the switcher.
        if let bar = statusBar, bar.superview != nil { addSubview(bar) }
    }

    // A pick from the browser: its session comes up first when it isn't the one on screen.
    private func jump(to id: PaneID, in name: String) {
        let land = { [weak self] in
            self?.focusPane(id)
            self?.followFocus(id)
        }

        guard name != session else {
            land()
            return
        }

        switchSession(to: name, then: land)
    }

    // MARK: Empty session

    // The session on screen has no panes: say which one it is. Held back until
    // its daemon has answered and any switch has settled, so a session that
    // is about to fill in never flashes it.
    func refreshEmptyHint() {
        let c = viewedCanvas
        guard c.welcomed, c.panes.isEmpty, !switchingSession, !sessionFadePending else {
            emptyHint?.removeFromSuperview()
            emptyHint = nil
            return
        }

        let view = emptyHint ?? EmptySessionView(frame: bounds)
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        view.show(session: session, keys: GCTConfig.current.keybinds[.newPane]?.description)
        emptyHint = view

        // Above the world, under the pickers and the bar.
        addSubview(view, positioned: .above, relativeTo: worldView)
    }

    // MARK: Command palette

    // The switcher or the palette is up and has the keyboard. Nothing takes it
    // back but closing it: not a summon from doom (you may have left to copy
    // something and come back to type), not hover focus, not a script's focus.
    var overlayOpen: Bool {
        switcher?.window != nil || palette?.window != nil
    }

    // A click outside either closes it, as esc does.
    private func closeOverlays() {
        if let s = switcher, s.window != nil { s.dismiss() }
        if let p = palette, p.window != nil { p.dismiss() }
    }

    func togglePalette() {
        dropComposition()
        if let palette {
            palette.dismiss()
            window?.makeFirstResponder(self)
            return
        }
        let p = PaletteView(frame: NSRect(x: bounds.midX - 320, y: bounds.midY - 240,
                                          width: 640, height: 480))
        p.onDismiss = { [weak self] in
            self?.window?.makeFirstResponder(self)
        }
        addSubview(p)
        palette = p
        p.present(paletteRows(), session: session)
        // Keep the bar on its own topmost layer, above the palette.
        if let bar = statusBar, bar.superview != nil { addSubview(bar) }
    }
}

// MARK: Resize zones as flags

extension PaneView.ResizeZone {
    var resizesW: Bool {
        switch self { case .w, .nw, .sw: return true; default: return false }
    }
    var resizesE: Bool {
        switch self { case .e, .ne, .se: return true; default: return false }
    }
    var resizesS: Bool {
        switch self { case .s, .sw, .se: return true; default: return false }
    }
    var resizesN: Bool {
        switch self { case .n, .nw, .ne: return true; default: return false }
    }
}


// MARK: NSRect bridge over Common.Overlap (pure Rect math, shared with gctd).
// Local drags/resizes resolve live under the cursor; daemon moves arrive
// pre-resolved. Both read the same geometry.
enum NSRectOverlap {
    static func from(_ r: NSRect) -> Rect {
        Rect(x: r.minX, y: r.minY, w: r.width, h: r.height)
    }
    static func to(_ r: Rect) -> NSRect {
        NSRect(x: r.x, y: r.y, width: r.w, height: r.h)
    }
    static func frames(of panes: [PaneID: PaneView], except id: PaneID) -> [Rect] {
        panes.values.filter { $0.id != id }.map { from($0.frame) }
    }
}

// MARK: Shared paths

enum CanvasPaths {
    static let supportDir = (NSHomeDirectory() as NSString)
        .appendingPathComponent("Library/Application Support/Grand Central Terminal")
    // GCT_SOCK matches the daemon's override (inherited by the gctd we spawn).
    static let sockPath = ProcessInfo.processInfo.environment["GCT_SOCK"]
        ?? supportDir + "/daemon.sock"
    static let daemonPath = supportDir + "/bin/gctd"
    // The daemon as its own app, inside this bundle (absent under `swift run`).
    static let daemonAppPath = Bundle.main.bundleURL
        .appendingPathComponent("Contents/Helpers/GCT Daemon.app").path
}

// MARK: - NSTextInputClient
// Conformance is what makes the text input system route dead keys and IMEs
// through this view while it is first responder.

extension CanvasView: NSTextInputClient {
    func hasMarkedText() -> Bool {
        markedText.length > 0
    }

    func markedRange() -> NSRange {
        guard markedText.length > 0 else { return NSRange() }
        return NSRange(0...(markedText.length - 1))
    }

    func selectedRange() -> NSRange {
        guard let host = focusedHost,
              let surface = host.surfaceIfOpen(),
              ghostty_surface_has_selection(surface) else { return NSRange() }
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else { return NSRange() }
        defer { ghostty_surface_free_text(surface, &text) }
        return NSRange(location: Int(text.offset_start), length: Int(text.offset_len))
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        switch string {
        case let v as NSAttributedString:
            markedText = NSMutableAttributedString(attributedString: v)
        case let v as String:
            markedText = NSMutableAttributedString(string: v)
        default:
            break
        }

        if markedText.length > 0, markedHost == nil {
            markedHost = focusedHost
        }

        // Outside a keyDown (e.g. the keyboard layout changed mid-composition)
        // update the preedit immediately; inside keyDown the caller does it.
        if keyTextAccumulator == nil {
            syncPreedit()
        }
    }

    func unmarkText() {
        guard markedText.length > 0 else { return }
        markedText.mutableString.setString("")
        syncPreedit()
        markedHost = nil
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    func attributedSubstring(forProposedRange range: NSRange,
                             actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    func characterIndex(for point: NSPoint) -> Int {
        0
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        // We must have an associated event.
        guard NSApp.currentEvent != nil else { return }

        var chars = ""
        switch string {
        case let v as NSAttributedString:
            chars = v.string
        case let v as NSString:
            // Korean IMEs can deliver a surrogate pair as two separate
            // insertText calls; buffer the lead half until the trail lands.
            if let lead = LeadSurrogate(v) {
                pendingLeadSurrogate = lead
                return
            }
            if let trail = TrailSurrogate(v) {
                chars = pendingLeadSurrogate?.encode(trail: trail) ?? ""
                pendingLeadSurrogate = nil
            } else {
                chars = v as String
                pendingLeadSurrogate = nil
            }
        default:
            return
        }

        // insertText ends any in-progress composition.
        unmarkText()

        // Inside a keyDown we just accumulate; keyDown sends it.
        if var acc = keyTextAccumulator {
            acc.append(chars)
            keyTextAccumulator = acc
            return
        }

        // Committed text outside a key event is still typed input, so it
        // must go through as a key event, never as a paste.
        if !chars.isEmpty, let host = focusedHost {
            _ = committedTextAction(GHOSTTY_ACTION_PRESS, text: chars, to: host)
        }
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window,
              let pane = hud.focusedID.flatMap({ hud.pane($0) }) ?? focusedID.flatMap({ panes[$0] }),
              let host = pane.host,
              let pt = host.imePoint() else {
            return .zero
        }

        var x = pt.x
        let y = pt.y
        var w = pt.width
        let h = pt.height

        // Dictation wants a point, not a rect.
        if range.length == 0, w > 0 {
            w = 0
            x += pt.width * Double(range.location)
        }

        // ghostty coordinates are top-left origin; AppKit is bottom-left.
        let hostHeight = pane.surfaceHostView.bounds.height
        let viewRect = NSRect(x: x, y: hostHeight - y, width: w, height: max(h, 0))

        // A HUD sits in view points: no camera to apply.
        if pane.superview === hud {
            return window.convertToScreen(convert(pane.surfaceHostView.convert(viewRect, to: self), to: nil))
        }

        // View geometry ignores the camera sublayerTransform, so convert
        // host -> world with AppKit, then apply the camera by hand.
        let worldRect = pane.surfaceHostView.convert(viewRect, to: worldView)
        let canvasRect = NSRect(
            origin: camera.worldToScreen(worldRect.origin),
            size: NSSize(width: worldRect.width * camera.scale,
                         height: worldRect.height * camera.scale))

        let winRect = convert(canvasRect, to: nil)
        return window.convertToScreen(winRect)
    }
}
