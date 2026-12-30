import AppKit

final class ScreenshotOverlayController: NSObject, NSWindowDelegate {
    private let panel: ScreenshotOverlayPanel
    private var overlayView: ScreenshotOverlayNSView?
    private let onClose: () -> Void
    private var didClose = false

    init(
        snapshot: FrozenScreenSnapshot,
        isChinese: Bool,
        captureMode: ScreenshotCaptureMode,
        lastRegion: CGRect? = nil,
        initialSelection: CGRect? = nil,
        client: PinClipClient,
        onAction: @escaping (ScreenshotOverlayAction) -> Void,
        onClose: @escaping () -> Void
    ) {
        let frame = snapshot.screen.frame
        let overlay = ScreenshotOverlayNSView(
            frame: NSRect(origin: .zero, size: frame.size),
            snapshot: snapshot,
            isChinese: isChinese,
            captureMode: captureMode,
            lastRegion: lastRegion,
            initialSelection: initialSelection,
            client: client,
            onAction: onAction
        )
        self.panel = ScreenshotOverlayPanel(screenFrame: frame)
        self.overlayView = overlay
        self.onClose = onClose
        super.init()

        panel.delegate = self
        panel.contentView = overlay
    }

    func show() {
        panel.setFrame(panel.frame, display: true)
        panel.makeKeyAndOrderFront(nil)
        ThemeLocaleService.activateApp()
        if let overlayView {
            panel.makeFirstResponder(overlayView)
        }
    }

    func closeAndCleanup() {
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        panel.delegate = nil
        panel.orderOut(nil)
        panel.setFrame(NSRect(x: 0, y: 0, width: 1, height: 1), display: false)
        panel.contentView = nil
        overlayView = nil
        onClose()
    }
}
