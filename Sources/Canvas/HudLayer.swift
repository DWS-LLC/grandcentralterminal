// HudLayer: panes locked to the screen. The camera never moves them.
//
//   CanvasView
//    ├─ worldView   panes under the camera transform
//    └─ HudLayer    panes in view points, one scale, every attached session
//
// A session switch parks the world; HUDs stay, so one layer holds the HUD
// panes of every session. The canvas routes mouse events here first: a
// HUD wins over whatever the camera has under it.
//
// Frames are in view points (y up), anchored to a corner (see HudPlacement),
// so a resized window keeps each HUD where it was docked.

import AppKit
import CGhostty
import Common

// Whether a HUD took an event, or the world gets it.
enum HudClaim {
    case taken
    case ignored
}

protocol HudLayerDelegate: AnyObject {
    // A click moved the keyboard here.
    func hudFocus(_ id: PaneID)
    // The pointer moved over a HUD: focus-follows-mouse decides.
    func hudHover(_ id: PaneID)
    // A drag ended: persist where it docked.
    func hudPlaced(_ id: PaneID, _ placement: HudPlacement)
    // A titlebar dot was let go on itself.
    func hudControl(_ id: PaneID, _ control: TitleControl, _ event: NSEvent)
    // Right-click on chrome.
    func hudMenu(_ id: PaneID, _ event: NSEvent)
}

final class HudLayer: NSView {
    weak var delegate: HudLayerDelegate?
    // Where HUDs may sit: the window minus bars, in view points.
    var viewport: () -> CGRect = { .zero }
    // Smallest HUD: the same cell floor as every pane.
    var floor: () -> Extent = { CellMetrics.fallback.floor }
    private(set) var focusedID: PaneID?

    // HUDs always render 1:1: the camera is not theirs.
    private static let scale: CGFloat = 1
    private static let edgeGrab: CGFloat = 5

    private var panes = [PaneID: PaneView]()
    private var places = [PaneID: HudPlacement]()
    // Back to front.
    private var order = [PaneID]()
    private var drag = Drag.none
    // Daemon moves and resizes ease there, like world panes.
    private lazy var glide: PaneGlide = {
        let g = PaneGlide()
        g.tween = { [weak self] rects in
            for r in rects { self?.panes[r.id]?.showFrame(NSRectOverlap.to(r.rect)) }
        }
        return g
    }()
    private var hoverID: PaneID?
    private var scrollOwner = ScrollOwner.none

    // Who a scroll gesture belongs to, momentum tail included.
    private enum ScrollOwner {
        case none
        case terminal(PaneID)
        case chrome
    }

    private enum Drag {
        case none
        case control(id: PaneID, control: TitleControl)
        case move(id: PaneID, grab: CGPoint)
        case resize(id: PaneID, zone: PaneView.ResizeZone, rect0: CGRect, start: CGPoint)
        case surface(id: PaneID, button: ghostty_input_mouse_button_e)
    }

    // The canvas takes every event itself; AppKit never routes one here.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        relayout()
    }

    // MARK: Panes

    var all: [PaneView] { order.compactMap { panes[$0] } }

    var focusedHost: SurfaceHost? { focusedID.flatMap { panes[$0]?.host } }

    func pane(_ id: PaneID) -> PaneView? { panes[id] }

    // What the HUDs cover right now, view points: camera fits keep clear of it.
    var occupied: [CGRect] { isHidden ? [] : all.map(\.frame) }

    func placement(of id: PaneID) -> HudPlacement? { places[id] }

    // Put a pane on the layer at `place`. Its frame lands first, so the
    // surface is sized from the real rect and the pty never sees a stray size.
    func seat(_ pane: PaneView, at place: HudPlacement) {
        if panes[pane.id] == nil {
            order.append(pane.id)
            addSubview(pane)
        }
        panes[pane.id] = pane
        places[pane.id] = place
        pane.setHudFrame(frame(of: place))
        pane.syncRenderZoom(camera: Self.scale)
        pane.syncTitleZoom(camera: Self.scale)
    }

    // The daemon moved or resized a HUD (another client, a script): it
    // glides there. Our own drag's echo is already there, so nothing moves.
    func move(_ id: PaneID, to place: HudPlacement) {
        guard let pane = panes[id] else { return }

        places[id] = place
        glideTo(pane, frame(of: place))
    }

    private func glideTo(_ pane: PaneView, _ rect: CGRect) {
        let to = NSRectOverlap.from(rect)
        let headed = glide.target(of: pane.id) ?? NSRectOverlap.from(pane.frame)
        guard headed != to else { return }

        let step = GlideStep(id: pane.id, from: NSRectOverlap.from(pane.frame), to: to)
        glide.run([step], duration: GCTConfig.current.cameraAnimDuration) { [weak self] rects in
            for r in rects { self?.panes[r.id]?.setHudFrame(NSRectOverlap.to(r.rect)) }
        }
    }

    // Off the layer, not closed: a released HUD goes back to the world,
    // a dead one is torn down by the caller.
    func take(_ id: PaneID) -> PaneView? {
        guard let pane = panes.removeValue(forKey: id) else { return nil }

        places.removeValue(forKey: id)
        order.removeAll { $0 == id }
        pane.removeFromSuperview()
        if focusedID == id { focusedID = nil }
        if hoverID == id { hoverID = nil }
        if case .terminal(let owner) = scrollOwner, owner == id { scrollOwner = .none }
        drag = .none
        return pane
    }

    func relayout() {
        for (id, pane) in panes {
            guard let place = places[id] else { continue }

            // Mid-glide: steer it to the new spot instead of popping.
            guard glide.target(of: id) == nil else {
                glideTo(pane, frame(of: place))
                continue
            }
            applyFrame(pane, frame(of: place))
        }
    }

    private func frame(of place: HudPlacement) -> CGRect {
        let v = viewport()
        let r = place.resolve(in: Rect(x: v.minX, y: v.minY, w: v.width, h: v.height),
                              floor: floor())
        return CGRect(x: r.x, y: r.y, width: r.w, height: r.h)
    }

    private func applyFrame(_ pane: PaneView, _ rect: CGRect) {
        guard pane.frame != rect else { return }

        pane.setHudFrame(rect)
    }

    // MARK: Focus, stacking, rendering

    func focus(_ id: PaneID) {
        guard let pane = panes[id] else { return }

        if let old = focusedID, old != id {
            panes[old]?.isFocused = false
            panes[old]?.host?.setFocus(false)
        }
        focusedID = id
        pane.isFocused = true
        pane.host?.setFocus(true)
        raise(id)
    }

    func blur() {
        guard let id = focusedID else { return }

        focusedID = nil
        panes[id]?.isFocused = false
        panes[id]?.host?.setFocus(false)
    }

    private func raise(_ id: PaneID) {
        guard let pane = panes[id], order.last != id else { return }

        order.removeAll { $0 == id }
        order.append(id)
        pane.removeFromSuperview()
        addSubview(pane)
    }

    // Renderers rest while the window is hidden, the layer is hidden, or a
    // HUD is off screen. VT keeps flowing, so a hidden HUD still notifies.
    func refreshOcclusion(windowVisible: Bool) {
        let live = windowVisible && !isHidden
        for pane in all {
            pane.host?.setOcclusion(live && bounds.intersects(pane.frame))
        }
    }

    func applyTheme(_ scheme: ColorScheme) {
        for pane in all {
            pane.host?.setColorScheme(scheme)
            pane.applyChrome()
            pane.syncSurfaceSize()
        }
    }

    // MARK: Hit testing

    func pane(at p: CGPoint, grab: CGFloat = 0) -> PaneView? {
        guard !isHidden else { return nil }

        for id in order.reversed() {
            if let pane = panes[id], pane.containsWorld(p, grab: grab) { return pane }
        }
        return nil
    }

    var isDragging: Bool {
        if case .none = drag { return false }

        return true
    }

    // MARK: Left button

    func mouseDown(_ event: NSEvent, at p: CGPoint) -> HudClaim {
        guard let pane = pane(at: p, grab: Self.edgeGrab) else { return .ignored }

        // Drags start from where it really is, not mid-glide.
        glide.finish()
        delegate?.hudFocus(pane.id)
        if let control = pane.control(at: p, camera: Self.scale) {
            pane.setControlPressed(control)
            drag = .control(id: pane.id, control: control)
            return .taken
        }
        if let zone = pane.resizeZone(at: p, screenTolerance: Self.edgeGrab) {
            drag = .resize(id: pane.id, zone: zone, rect0: pane.frame, start: p)
            return .taken
        }
        if pane.isInTitlebar(p) {
            drag = .move(id: pane.id, grab: CGPoint(x: p.x - pane.frame.minX,
                                                    y: p.y - pane.frame.minY))
            return .taken
        }

        let button: ghostty_input_mouse_button_e =
            switch event.buttonNumber {
            case 1: GHOSTTY_MOUSE_RIGHT
            case 2: GHOSTTY_MOUSE_MIDDLE
            default: GHOSTTY_MOUSE_LEFT
            }
        pressSurface(pane, at: p, event, button)
        return .taken
    }

    func mouseDragged(_ event: NSEvent, at p: CGPoint) -> HudClaim {
        switch drag {
        case .none:
            return .ignored
        case .control(let id, let control):
            // Held dot: lit while the pointer is on it, released when it slides off.
            let over = panes[id]?.control(at: p, camera: Self.scale) == control
            panes[id]?.setControlPressed(over ? control : nil)
        case .move(let id, let grab):
            guard let pane = panes[id] else { return .taken }

            var r = pane.frame
            r.origin = CGPoint(x: p.x - grab.x, y: p.y - grab.y)
            dock(pane, clamped(r))
        case .resize(let id, let zone, let rect0, let start):
            guard let pane = panes[id] else { return .taken }

            dock(pane, clamped(resized(rect0, zone, by: CGPoint(x: p.x - start.x,
                                                                y: p.y - start.y))))
        case .surface(let id, _):
            // Selection inside the terminal needs the position while held.
            guard let pane = panes[id] else { return .taken }

            let local = pane.surfacePoint(at: p)
            pane.host?.mousePos(x: local.x, y: local.y, mods: GhosttyMods(event.modifierFlags))
        }
        return .taken
    }

    func mouseUp(_ event: NSEvent, at p: CGPoint) -> HudClaim {
        let held = drag
        drag = .none

        switch held {
        case .none:
            return .ignored
        case .control(let id, let control):
            panes[id]?.setControlPressed(nil)
            if panes[id]?.control(at: p, camera: Self.scale) == control {
                delegate?.hudControl(id, control, event)
            }
        case .move(let id, _), .resize(let id, _, _, _):
            if let place = places[id] { delegate?.hudPlaced(id, place) }
        case .surface(let id, let button):
            guard let pane = panes[id] else { return .taken }

            let local = pane.surfacePoint(at: p)
            let mods = GhosttyMods(event.modifierFlags)
            pane.host?.mousePos(x: local.x, y: local.y, mods: mods)
            pane.host?.mouseButton(GHOSTTY_MOUSE_RELEASE, button, mods)
        }
        return .taken
    }

    // MARK: Right button

    // Chrome opens the menu; the terminal keeps its own right-clicks.
    func rightMouseDown(_ event: NSEvent, at p: CGPoint) -> HudClaim {
        guard let pane = pane(at: p, grab: Self.edgeGrab) else { return .ignored }

        delegate?.hudFocus(pane.id)
        guard pane.surfaceContains(p) else {
            delegate?.hudMenu(pane.id, event)
            return .taken
        }

        pressSurface(pane, at: p, event, GHOSTTY_MOUSE_RIGHT)
        return .taken
    }

    // MARK: Hover and wheel

    func mouseMoved(at p: CGPoint, mods: ghostty_input_mods_e) -> HudClaim {
        let hovered = pane(at: p)
        if let old = hoverID, old != hovered?.id {
            panes[old]?.host?.mousePos(x: -1, y: -1, mods: mods)
            panes[old]?.setControlHover(.away)
        }
        hoverID = hovered?.id

        guard let h = hovered else { return .ignored }

        if h.id != focusedID, !isDragging { delegate?.hudHover(h.id) }
        let local = h.surfacePoint(at: p)
        h.host?.mousePos(x: local.x, y: local.y, mods: mods)
        h.setControlHover(h.controlHover(at: p, camera: Self.scale))
        return .taken
    }

    // A gesture's first event picks its owner and the momentum tail keeps
    // it: a flick that began on a HUD never coasts into the camera.
    func scroll(_ event: NSEvent, at p: CGPoint) -> HudClaim {
        let momentum = event.momentumPhase != []
        if !momentum, event.phase.contains(.began) || event.phase == [] {
            scrollOwner = Self.scrollOwner(of: pane(at: p), at: p)
        }
        defer {
            let wheel = !momentum && event.phase == []
            if wheel || event.momentumPhase.contains(.ended)
                || event.momentumPhase.contains(.cancelled) {
                scrollOwner = .none
            }
        }

        switch scrollOwner {
        case .none:
            return .ignored
        case .chrome:
            // Over a HUD's chrome nothing scrolls, and nothing beneath it does.
            return .taken
        case .terminal(let id):
            guard let pane = panes[id] else { return .taken }

            scrollTerminal(pane, event)
            return .taken
        }
    }

    private static func scrollOwner(of pane: PaneView?, at p: CGPoint) -> ScrollOwner {
        guard let pane else { return .none }

        return pane.surfaceContains(p) ? .terminal(pane.id) : .chrome
    }

    private func scrollTerminal(_ pane: PaneView, _ event: NSEvent) {
        let m = event.hasPreciseScrollingDeltas ? 2.0 : 1.0
        pane.host?.mouseScroll(x: event.scrollingDeltaX * m, y: event.scrollingDeltaY * m,
                               mods: GhosttyScrollMods(event))
    }

    // MARK: Helpers

    private func pressSurface(_ pane: PaneView, at p: CGPoint, _ event: NSEvent,
                              _ button: ghostty_input_mouse_button_e) {
        let local = pane.surfacePoint(at: p)
        let mods = GhosttyMods(event.modifierFlags)
        // ⌘-click: ghostty may have missed the ⌘ press, so re-arm the link first.
        if event.modifierFlags.contains(.command) {
            pane.host?.mousePos(x: -1, y: -1, mods: mods)
        }
        pane.host?.mousePos(x: local.x, y: local.y, mods: mods)
        pane.host?.mouseButton(GHOSTTY_MOUSE_PRESS, button, mods)
        drag = .surface(id: pane.id, button: button)
    }

    // Live drag: the frame follows the pointer, the placement follows the frame.
    private func dock(_ pane: PaneView, _ rect: CGRect) {
        let v = viewport()
        places[pane.id] = HudPlacement.from(
            Rect(x: rect.minX, y: rect.minY, w: rect.width, h: rect.height),
            in: Rect(x: v.minX, y: v.minY, w: v.width, h: v.height))
        applyFrame(pane, rect)
    }

    private func clamped(_ rect: CGRect) -> CGRect {
        let v = viewport()
        var r = rect
        r.origin.x = min(max(r.minX, v.minX), max(v.minX, v.maxX - r.width))
        r.origin.y = min(max(r.minY, v.minY), max(v.minY, v.maxY - r.height))
        return r
    }

    // The edge under the grab follows the pointer; the opposite one stays.
    private func resized(_ rect0: CGRect, _ zone: PaneView.ResizeZone, by d: CGPoint) -> CGRect {
        var r = rect0
        if zone.resizesW {
            r.origin.x += d.x
            r.size.width -= d.x
        }
        if zone.resizesE { r.size.width += d.x }
        if zone.resizesS {
            r.origin.y += d.y
            r.size.height -= d.y
        }
        if zone.resizesN { r.size.height += d.y }

        let f = floor()
        let minW = CGFloat(f.w), minH = CGFloat(f.h)
        if r.width < minW {
            if zone.resizesW { r.origin.x = rect0.maxX - minW }
            r.size.width = minW
        }
        if r.height < minH {
            if zone.resizesS { r.origin.y = rect0.maxY - minH }
            r.size.height = minH
        }
        return r.intersection(viewport())
    }
}
