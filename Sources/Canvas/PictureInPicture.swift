// Picture-in-picture awareness for camera fits.
//
// The system PiP window floats above every app, so a fit that targets the
// whole viewport lands panes underneath it. This finds the window; the
// canvas hands its rect to FreeSpace, with the HUDs', to pick the free
// strip. Lower-level window-list mechanics stay in here.

import AppKit

enum PictureInPicture {
    private static let pipName = "picture in picture"

    // The PiP window in view coords (y-up); nil without one or when
    // `pip-aware` is off.
    static func rect(in view: NSView) -> CGRect? {
        guard GCTConfig.current.pipAware else { return nil }
        return windowRect(in: view)
    }

    // First PiP window on screen, in `view` coords. The window list needs
    // no screen-recording permission for owner + bounds; the title only
    // shows with it, so the owner ("Picture in Picture" for Safari/system
    // video PiP) is the primary match and the title the fallback
    // (Chrome, Firefox).
    private static func windowRect(in view: NSView) -> CGRect? {
        guard let window = view.window, let primary = NSScreen.screens.first,
              let list = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                  as? [[String: Any]] else { return nil }

        for info in list {
            guard isPiP(info),
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let quartz = CGRect(dictionaryRepresentation: dict),
                  !quartz.isEmpty else { continue }

            // Quartz is y-down from the primary's top; Cocoa is y-up from
            // its bottom.
            let screen = CGRect(x: quartz.minX,
                                y: primary.frame.height - quartz.maxY,
                                width: quartz.width, height: quartz.height)
            return view.convert(window.convertFromScreen(screen), from: nil)
        }
        return nil
    }

    private static func isPiP(_ info: [String: Any]) -> Bool {
        let owner = info[kCGWindowOwnerName as String] as? String ?? ""
        let title = info[kCGWindowName as String] as? String ?? ""
        return [owner, title].contains {
            $0.lowercased().replacingOccurrences(of: "-", with: " ") == pipName
        }
    }
}
