// Quick Look over the canvas: ⇧⌘-click or ⌘Y on a path, or a program in a
// remote pane opening a file. AppKit finds the panel's controller by walking
// up from the first responder, which is the canvas.

import AppKit
import QuickLookUI

final class LinkPreview: NSObject, QLPreviewPanelDataSource {
    private var file: URL?

    var hasFile: Bool { file != nil }

    func show(_ url: URL) {
        file = url
        guard let panel = QLPreviewPanel.shared() else { return }

        if panel.isVisible {
            panel.reloadData()
            return
        }
        panel.makeKeyAndOrderFront(nil)
    }

    /// True when a preview was up and now isn't.
    func close() -> Bool {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(),
              panel.isVisible else { return false }

        panel.orderOut(nil)
        return true
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        file == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        file as NSURL?
    }
}

extension CanvasView {
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        preview.hasFile
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = preview
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
    }
}
