import AppKit

/// Cross-window non-activating transient HUD presenter with single-instance ownership.
final class TransientHUDPresenter {
    private var panel: NSPanel?
    private var dismissWorkItem: DispatchWorkItem?

    func show(
        text: String,
        symbol: String,
        tint: NSColor,
        screenFrame: NSRect
    ) {
        dismiss()

        let hudView = PinHUDAppKitView(frame: .zero)
        hudView.translatesAutoresizingMaskIntoConstraints = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 44))
        host.addSubview(hudView)
        NSLayoutConstraint.activate([
            hudView.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            hudView.centerYAnchor.constraint(equalTo: host.centerYAnchor)
        ])

        let panelW: CGFloat = 320
        let panelH: CGFloat = 44
        let origin = NSPoint(
            x: screenFrame.midX - panelW / 2,
            y: screenFrame.minY + 72
        )
        let created = NSPanel(
            contentRect: NSRect(origin: origin, size: NSSize(width: panelW, height: panelH)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.level = .floating
        created.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        created.backgroundColor = .clear
        created.isOpaque = false
        created.hasShadow = false
        created.ignoresMouseEvents = true
        created.contentView = host
        created.orderFrontRegardless()
        panel = created

        hudView.show(text: text, symbol: symbol, tint: tint, duration: 1.6)

        let dismissWork = DispatchWorkItem { [weak self] in
            self?.dismiss()
        }
        dismissWorkItem = dismissWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.9, execute: dismissWork)
    }

    func showOnCursorScreen(
        text: String,
        symbol: String,
        tint: NSColor
    ) {
        let cursor = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main else {
            return
        }
        show(text: text, symbol: symbol, tint: tint, screenFrame: screen.visibleFrame)
    }

    func dismiss() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        panel?.orderOut(nil)
        panel = nil
    }
}
