// HUD panes on the canvas: locking a pane to the screen, and back.
//
//   world pane ──lock──► HUD pane           HUD pane ──release──► world pane
//   (camera moves it)    (HudLayer, 1:1)    (on screen where it was)
//
// The daemon owns the flag (PaneMeta.hud, persisted and broadcast); this
// side seats the view on the right layer when the meta says so. A locked
// pane keeps its on-screen rect, so nothing jumps either way.

import AppKit
import Common

extension CanvasView: HudLayerDelegate {
    func setupHud() {
        hud.frame = bounds
        hud.autoresizingMask = [.width, .height]
        hud.delegate = self
        addSubview(hud, positioned: .above, relativeTo: worldView)
    }

    /// A pane by canvas id, HUD or world. A HUD is found whichever session
    /// is on screen; a world pane only in the session `cur` points at.
    func anyPane(_ id: PaneID) -> PaneView? {
        panes[id] ?? hud.pane(id)
    }

    // MARK: Lock and release

    /// Lock the focused world pane to the screen, or release the focused HUD.
    func toggleHud() {
        if let hudID = hud.focusedID {
            releaseHud(hudID)
            return
        }
        guard let id = focusedID, let pane = panes[id] else { return }

        lockHud(pane)
    }

    private func lockHud(_ pane: PaneView) {
        guard hub.supportsHud(pane.id) else {
            NSSound.beep()
            return
        }

        let world = worldFrame(pane)
        let onScreen = CGRect(origin: camera.worldToScreen(world.origin),
                              size: CGSize(width: world.width * camera.scale,
                                           height: world.height * camera.scale))
        let v = hud.viewport()
        let place = HudPlacement.from(
            Rect(x: onScreen.minX, y: onScreen.minY, w: onScreen.width, h: onScreen.height),
            in: Rect(x: v.minX, y: v.minY, w: v.width, h: v.height))

        hub.setHud(SetHud(id: pane.id, hud: place, rect: NSRectOverlap.from(world)))
    }

    private func releaseHud(_ id: PaneID) {
        guard let pane = hud.pane(id), let place = hud.placement(of: id) else { return }

        let v = hud.viewport()
        let screen = place.resolve(in: Rect(x: v.minX, y: v.minY, w: v.width, h: v.height),
                                   floor: hud.floor())
        let origin = camera.screenToWorld(CGPoint(x: screen.x, y: screen.y))
        let world = Rect(x: origin.x, y: origin.y,
                         w: camera.screenToWorldDistance(screen.w),
                         h: camera.screenToWorldDistance(screen.h))

        hub.setHud(SetHud(id: pane.id, hud: nil, rect: world))
    }

    /// Hide or show every HUD at once. They keep running while hidden.
    func toggleHudVisible() {
        hud.isHidden.toggle()
        if hud.isHidden { blurHud() }
        refreshOcclusion()
    }

    // MARK: Daemon meta

    /// The daemon's word on a pane that is, was, or becomes a HUD.
    /// `.ignored` = a plain world pane, the usual path applies.
    func applyHudMeta(_ m: PaneMeta) -> HudClaim {
        // Already a HUD: moved, resized, or released.
        if let pane = hud.pane(m.id) {
            guard let place = m.hud else {
                releaseToWorld(pane, m)
                return .taken
            }

            pane.update(meta: m)
            hud.move(m.id, to: place)
            autoNameRefresh.schedule()
            return .taken
        }

        // A world pane the daemon just locked.
        guard let place = m.hud, let pane = panes[m.id] else { return .ignored }

        lockToScreen(pane, m, place)
        return .taken
    }

    private func lockToScreen(_ pane: PaneView, _ m: PaneMeta, _ place: HudPlacement) {
        let wasFocused = focusedID == m.id
        pane.removeFromSuperview()
        panes.removeValue(forKey: m.id)
        zOrder.removeAll { $0 == m.id }
        selectedIDs.remove(m.id)
        if wasFocused { cur.focusedID = nil }

        pane.isHidden = false
        pane.isSelected = false
        pane.update(meta: m)
        hud.seat(pane, at: place)
        // The hidden-session veil came off with the pane; HUDs always show.
        pane.host?.setOcclusion(true)

        refreshGroupViews()
        refreshEmptyHint()
        autoNameRefresh.schedule()
        refreshOcclusion()
        guard wasFocused || hud.focusedID == m.id else { return }

        focusHud(m.id)
    }

    private func releaseToWorld(_ pane: PaneView, _ m: PaneMeta) {
        let wasFocused = hud.focusedID == m.id
        _ = hud.take(m.id)

        panes[m.id] = pane
        zOrder.append(m.id)
        worldView.addSubview(pane)
        pane.update(meta: m)
        pane.syncRenderZoom(camera: camera.scale)
        pane.syncTitleZoom(camera: camera.scale)
        // A parked session keeps its panes hidden until it is shown.
        if cur !== viewedCanvas {
            pane.isHidden = true
            pane.host?.setOcclusion(false)
        }

        restackFloating()
        refreshGroupViews()
        refreshEmptyHint()
        autoNameRefresh.schedule()
        refreshOcclusion()
        if wasFocused { focusPane(m.id) }
    }

    /// A HUD's program ended or its session detached: take it down.
    func tearDownHud(_ pane: PaneView) {
        _ = hud.take(pane.id)
        pane.host?.close()
        if linkPane == pane.id {
            linkPane = nil
            NSCursor.arrow.set()
        }
        refreshEmptyHint()
    }

    /// A HUD built from a welcome or a create: no focus, no camera.
    /// Attach after the surface exists; the daemon answers with the ring.
    func finishHud(_ pane: PaneView) {
        autoNameRefresh.schedule()
        cur.welcomed = true
        refreshEmptyHint()
        hub.attachPane(AttachPane(id: pane.id, cols: 80, rows: 24))

        // One layout pass later, push the real pixel size.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.hud.pane(pane.id)?.syncSurfaceSize()
            self?.refreshOcclusion()
        }
    }

    // MARK: HudLayerDelegate

    func hudFocus(_ id: PaneID) {
        focusHud(id)
    }

    func hudHover(_ id: PaneID) {
        guard GCTConfig.current.focusFollowsMouse, !overlayOpen else { return }

        focusHud(id)
    }

    // Where a drag left a HUD. The world rect rides along unchanged.
    func hudPlaced(_ id: PaneID, _ placement: HudPlacement) {
        guard let pane = hud.pane(id) else { return }

        hub.setHud(SetHud(id: id, hud: placement, rect: pane.meta.rect))
    }

    // Each dot is an action the keyboard has, run on this HUD. The float
    // dot lets go of the screen: a HUD is already as floating as it gets.
    func hudControl(_ id: PaneID, _ control: TitleControl, _ event: NSEvent) {
        switch control {
        case .close: closePane(id)
        case .float: releaseHud(id)
        case .zoom: break
        case .menu: hudMenu(id, event)
        }
    }

    func hudMenu(_ id: PaneID, _ event: NSEvent) {
        let menu = NSMenu()
        let release = NSMenuItem(title: "Release from screen",
                                 action: #selector(releaseHudFromMenu(_:)), keyEquivalent: "")
        release.target = self
        release.representedObject = id.uuid.uuidString
        menu.addItem(release)
        menu.addItem(.separator())

        let close = NSMenuItem(title: "Close",
                               action: #selector(closeHudFromMenu(_:)), keyEquivalent: "")
        close.target = self
        close.representedObject = id.uuid.uuidString
        menu.addItem(close)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func releaseHudFromMenu(_ sender: NSMenuItem) {
        guard let id = hudID(of: sender) else { return }

        releaseHud(id)
    }

    @objc private func closeHudFromMenu(_ sender: NSMenuItem) {
        guard let id = hudID(of: sender) else { return }

        closePane(id)
    }

    private func hudID(of item: NSMenuItem) -> PaneID? {
        guard let text = item.representedObject as? String else { return nil }

        return PaneID(string: text)
    }
}
