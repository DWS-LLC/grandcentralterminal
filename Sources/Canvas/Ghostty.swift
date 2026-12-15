// Global libghostty init: config, runtime callbacks, tick pump.

import AppKit
import CGhostty
import Common

protocol GhosttyAppDelegate: AnyObject {
    // Terminal grid changed — forward to daemon TIOCSWINSZ.
    func surfaceResize(_ host: SurfaceHost, _ grid: TerminalGrid, initial: Bool)
    // Terminal wants its pane closed (shell exited or close request).
    func surfaceClose(_ host: SurfaceHost, confirmed: Bool)
    // Program title (OSC 0/2).
    func surfaceTitle(_ host: SurfaceHost, _ title: String)
    // Shell reported its cwd (OSC 7).
    func surfacePwd(_ host: SurfaceHost, _ pwd: String)
    // Bell.
    func surfaceBell(_ host: SurfaceHost)
    // Desktop notification request (OSC 9 / OSC 777;notify).
    func surfaceNotify(_ host: SurfaceHost, title: String?, body: String)
    // OSC 9;4 progress: state is ghostty's (remove, set, error, ...), progress 0-100 or nil.
    func surfaceProgress(_ host: SurfaceHost, state: String, progress: Int?)
    // The program wrote text to the clipboard (OSC 52 and friends), once allowed.
    func surfaceClipboard(_ host: SurfaceHost, text: String)
    // Cursor over a clickable link or not (hand cursor).
    func surfacePointer(_ host: SurfaceHost, _ shape: PointerShape)
    // Hovered link's URL, nil once the cursor leaves it.
    func surfaceLink(_ host: SurfaceHost, _ url: String?)
    // ⌘-clicked link (URL or bare path) to open.
    func surfaceOpen(_ host: SurfaceHost, _ url: String)
}

// The only cursor distinction GCT makes over a terminal.
enum PointerShape {
    case arrow, link
}

// Which half of `theme = light:x,dark:y` ghostty resolves to.
enum ColorScheme {
    case light, dark

    var ghostty: ghostty_color_scheme_e {
        self == .dark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT
    }
}

// Resolved colors from the finalized config (theme included), for the
// canvas and titlebar "ghostty" passthroughs. Nil where unset.
struct GhosttyColors {
    var background: NSColor?
    var foreground: NSColor?
    var titlebarBackground: NSColor?
    var titlebarForeground: NSColor?
    // ANSI 0-15 of the resolved palette; empty when unavailable.
    var palette = [NSColor]()
}

final class GhosttyApp: @unchecked Sendable {
    private weak var delegate: (any GhosttyAppDelegate)?
    private(set) var app: UnsafeMutableRawPointer?
    private var config: UnsafeMutableRawPointer?
    private(set) var colors = GhosttyColors()
    private var measuredScale: Double = 0
    private var measurements = [Float: ghostty_grid_metrics_s]()

    // Measure at the screen backing scale, even when the focused pane is
    // rasterized at a different camera zoom. No live surface is required.
    func gridMetrics(scale: Double, fontSize: Float) -> (cell: CGSize, padding: CGSize, pixels: CellPixels)? {
        guard let app, scale > 0 else { return nil }
        if scale != measuredScale {
            measuredScale = scale
            measurements.removeAll()
        }
        if measurements[fontSize] == nil {
            var m = ghostty_grid_metrics_s()
            guard ghostty_app_grid_metrics(app, scale, fontSize, &m),
                  m.cell_width_px > 0, m.cell_height_px > 0 else { return nil }
            measurements[fontSize] = m
        }
        guard let m = measurements[fontSize],
              let pixels = CellPixels(width: m.cell_width_px, height: m.cell_height_px) else { return nil }
        return (CGSize(width: Double(m.cell_width_px) / scale, height: Double(m.cell_height_px) / scale),
                CGSize(width: Double(m.padding_x_px) / scale, height: Double(m.padding_y_px) / scale),
                pixels)
    }

    init(delegate: any GhosttyAppDelegate, loadUserConfig: Bool = true) {
        self.delegate = delegate

        var argv: [UnsafeMutablePointer<CChar>?] = [nil]
        _ = ghostty_init(0, &argv)

        let cfg = GhosttyApp.loadConfig(loadUserConfig: loadUserConfig)
        config = UnsafeMutableRawPointer(cfg)
        colors = GhosttyApp.colors(of: cfg)

        // Every field is non-null in the header now, so the runtime config
        // is built whole rather than zero-initialized and filled in.
        var runtime = ghostty_runtime_config_s(
            userdata: Unmanaged.passUnretained(self).toOpaque(),
            supports_selection_clipboard: false,
            wakeup_cb: { ud in
                let me = Unmanaged<GhosttyApp>.fromOpaque(ud!).takeUnretainedValue()
                DispatchQueue.main.async { me.pump() }
            },
            action_cb: { app, target, action in
                GhosttyApp.handleAction(app, target, action)
            },
            read_clipboard_cb: { ud, location, state, mimes, count, list in
                GhosttyClipboard.read(ud, location, state, mimes, count, list)
            },
            confirm_read_clipboard_cb: { ud, confirm, state, request in
                GhosttyClipboard.confirm(ud, confirm, state, request)
            },
            write_clipboard_cb: { ud, location, contents, count, confirm in
                GhosttyClipboard.write(ud, location, contents, count, confirm)
            },
            close_surface_cb: { ud, confirmed in
                // Surface userdata is the owning SurfaceHost.
                let host = Unmanaged<SurfaceHost>.fromOpaque(ud!).takeUnretainedValue()
                DispatchQueue.main.async {
                    host.delegate?.surfaceClose(host, confirmed: confirmed)
                }
            })

        app = ghostty_app_new(&runtime, cfg)
        guard app != nil else {
            fatalError("ghostty_app_new failed")
        }

        // App mailbox pump.
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.pump()
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    // Base look first, then the user's own ghostty config wins on every
    // key it sets (config-file includes included below).
    private static func loadConfig(loadUserConfig: Bool = true) -> ghostty_config_t {
        guard let cfg = ghostty_config_new() else { fatalError("ghostty_config_new failed") }
        ghostty_config_load_file(cfg, GhosttyApp.baseConfigPath())
        if loadUserConfig { ghostty_config_load_default_files(cfg) }
        ghostty_config_load_recursive_files(cfg)
        ghostty_config_finalize(cfg)
        logDiagnostics(cfg)
        return cfg
    }

    // Keys the embedded ghostty rejected from the user's config (typos,
    // app-only options): surfaced so a "my setting does nothing" has an answer.
    private static func logDiagnostics(_ cfg: ghostty_config_t) {
        let count = ghostty_config_diagnostics_count(cfg)
        for i in 0..<count {
            let d = ghostty_config_get_diagnostic(cfg, i)
            NSLog("[gct] ghostty config: \(String(cString: d.message))")
        }
    }

    private static func colors(of cfg: ghostty_config_t) -> GhosttyColors {
        GhosttyColors(
            background: color("background", of: cfg),
            foreground: color("foreground", of: cfg),
            titlebarBackground: color("window-titlebar-background", of: cfg),
            titlebarForeground: color("window-titlebar-foreground", of: cfg),
            palette: palette(of: cfg))
    }

    private static let ansiCount = 16

    // The 16 ANSI colors of the finalized palette (theme included).
    private static func palette(of cfg: ghostty_config_t) -> [NSColor] {
        var p = ghostty_config_palette_s()
        let key = "palette"
        guard ghostty_config_get(cfg, &p, key, UInt(key.utf8.count)) else { return [] }
        return withUnsafePointer(to: &p.colors) {
            $0.withMemoryRebound(to: ghostty_config_color_s.self, capacity: 256) { base in
                (0..<ansiCount).map { i in
                    let c = base[i]
                    return NSColor(red: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255,
                                   blue: CGFloat(c.b) / 255, alpha: 1)
                }
            }
        }
    }

    // False from ghostty_config_get = unset optional key.
    private static func color(_ key: String, of cfg: ghostty_config_t) -> NSColor? {
        var color = ghostty_config_color_s()
        guard ghostty_config_get(cfg, &color, key, UInt(key.utf8.count)) else {
            return nil
        }
        return NSColor(red: CGFloat(color.r) / 255, green: CGFloat(color.g) / 255,
                       blue: CGFloat(color.b) / 255, alpha: 1)
    }

    // Re-read the ghostty config into every live surface (the app update
    // fans out), so reload-config swaps palette + font, not just chrome.
    func reloadConfig() {
        guard let app else { return }
        measurements.removeAll()
        let cfg = GhosttyApp.loadConfig()
        ghostty_app_update_config(app, cfg)
        if let config { ghostty_config_free(config) }
        config = UnsafeMutableRawPointer(cfg)
    }

    // App-level scheme; new surfaces inherit it, live ones need
    // SurfaceHost.setColorScheme. ghostty answers via handleConfig.
    func setColorScheme(_ scheme: ColorScheme) {
        guard let app else { return }
        ghostty_app_set_color_scheme(app, scheme.ghostty)
    }

    deinit {
        if let config { ghostty_config_free(config) }
        if let app { ghostty_app_free(app) }
    }

    private func pump() {
        guard let app else { return }
        ghostty_app_tick(app)
    }

    // Default config file: canvas look. Loaded before the user's config so
    // ~/.config/ghostty/config still wins on every key. Colors ship as a
    // theme: ghostty replays explicit keys over themes, so a bare
    // `background` here would beat the user's `theme`.
    private static func baseConfigPath() -> String {
        let path = NSTemporaryDirectory() + "gct-ghostty-config"
        let cfg = """
        # Grand Central Terminal defaults
        theme = \(baseThemePath())
        font-size = 13
        window-padding-x = 8
        window-padding-y = 6
        window-padding-balance = true
        cursor-style = block
        cursor-style-blink = true
        copy-on-select = false
        """
        try? Data(cfg.utf8).write(to: URL(fileURLWithPath: path))
        return path
    }

    private static func baseThemePath() -> String {
        let path = NSTemporaryDirectory() + "gct-ghostty-theme"
        let theme = """
        background = #000000
        foreground = #c8c8c8
        """
        try? Data(theme.utf8).write(to: URL(fileURLWithPath: path))
        return path
    }

    // MARK: Actions from the core

    private static func handleAction(
        _ app: ghostty_app_t,
        _ target: ghostty_target_s,
        _ action: ghostty_action_s
    ) -> Bool {
        if let ud = ghostty_app_userdata(app),
           Unmanaged<GhosttyApp>.fromOpaque(ud).takeUnretainedValue()
               .handleConfig(target, action) {
            return true
        }

        guard target.tag == GHOSTTY_TARGET_SURFACE,
              let surface = target.target.surface,
              let host = SurfaceHost.from(surface) else { return false }

        switch action.tag {
        case GHOSTTY_ACTION_SET_TITLE, GHOSTTY_ACTION_SET_TAB_TITLE:
            let t = action.action.set_title.title
            host.delegate?.surfaceTitle(host, String(cString: t))
            return true
        case GHOSTTY_ACTION_PWD:
            host.delegate?.surfacePwd(host, String(cString: action.action.pwd.pwd))
            return true
        case GHOSTTY_ACTION_RING_BELL:
            host.delegate?.surfaceBell(host)
            return true
        case GHOSTTY_ACTION_DESKTOP_NOTIFICATION:
            let n = action.action.desktop_notification
            let title = String(cString: n.title)
            let body = String(cString: n.body)
            host.delegate?.surfaceNotify(host, title: title.isEmpty ? nil : title, body: body)
            return true
        case GHOSTTY_ACTION_PROGRESS_REPORT:
            let r = action.action.progress_report
            host.delegate?.surfaceProgress(host, state: Self.progressName(r.state), progress: r.progress < 0 ? nil : Int(r.progress))
            return true
        case GHOSTTY_ACTION_MOUSE_SHAPE:
            let link = action.action.mouse_shape == GHOSTTY_MOUSE_SHAPE_POINTER
            host.delegate?.surfacePointer(host, link ? .link : .arrow)
            return true
        case GHOSTTY_ACTION_MOUSE_OVER_LINK:
            // Empty URL = left the link.
            let v = action.action.mouse_over_link
            let url = v.len > 0 ? String(decoding: Data(bytes: v.url, count: v.len), as: UTF8.self) : nil
            host.delegate?.surfaceLink(host, url)
            return true
        case GHOSTTY_ACTION_OPEN_URL:
            // Unhandled, libghostty silently drops the click.
            let v = action.action.open_url
            guard v.len > 0 else { return true }
            host.delegate?.surfaceOpen(host, String(decoding: Data(bytes: v.url, count: Int(v.len)), as: UTF8.self))
            return true
        default:
            return false
        }
    }

    private static func progressName(_ s: ghostty_action_progress_report_state_e) -> String {
        switch s {
        case GHOSTTY_PROGRESS_STATE_SET: return "set"
        case GHOSTTY_PROGRESS_STATE_ERROR: return "error"
        case GHOSTTY_PROGRESS_STATE_INDETERMINATE: return "indeterminate"
        case GHOSTTY_PROGRESS_STATE_PAUSE: return "pause"
        default: return "remove"
        }
    }

    // Light/dark switch: ghostty asks for a soft reload (re-apply our
    // config under the new scheme), then the app reload reports the
    // resolved config, whose colors feed the canvas/titlebar passthroughs.
    // Hard reloads (ghostty's own keybind) stay unhandled.
    private func handleConfig(_ target: ghostty_target_s, _ action: ghostty_action_s) -> Bool {
        switch action.tag {
        case GHOSTTY_ACTION_RELOAD_CONFIG:
            guard action.action.reload_config.soft else { return false }
            reapplyConfig(target)
            return true
        case GHOSTTY_ACTION_CONFIG_CHANGE:
            guard target.tag == GHOSTTY_TARGET_APP else { return true }
            measurements.removeAll()
            colors = GhosttyApp.colors(of: action.action.config_change.config)
            return true
        default:
            return false
        }
    }

    private func reapplyConfig(_ target: ghostty_target_s) {
        guard let config else { return }
        if target.tag == GHOSTTY_TARGET_SURFACE, let surface = target.target.surface {
            ghostty_surface_update_config(surface, config)
            return
        }

        guard let app else { return }
        ghostty_app_update_config(app, config)
    }
}
