import AppKit
import SwiftUI

struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

/// Floating vibrancy panel suitable for Raycast / Maccy style clipboard, translate & pin overlays.
final class FloatingPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onResignKeyCallback: (() -> Void)?
    var onScrollWheel: ((CGFloat) -> Void)?

    override init(
        contentRect: NSRect,
        styleMask: NSWindow.StyleMask = [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
        backing: NSWindow.BackingStoreType = .buffered,
        defer flag: Bool = false
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: styleMask,
            backing: backing,
            defer: flag
        )
        isFloatingPanel = true
        level = .floating
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        if let onEscape {
            onEscape()
        } else {
            close()
        }
    }

    override func performClose(_ sender: Any?) {
        if let onEscape {
            onEscape()
        } else {
            close()
        }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(NSWindow.performClose(_:)) {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    override func resignKey() {
        super.resignKey()
        onResignKeyCallback?()
    }

    override func scrollWheel(with event: NSEvent) {
        if let onScrollWheel, abs(event.scrollingDeltaY) > 0.1 {
            onScrollWheel(event.scrollingDeltaY)
            return
        }
        super.scrollWheel(with: event)
    }

    /// Centers the panel on the display currently containing the mouse cursor.
    func centerOnCursorScreen() {
        let mouseLoc = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main
        guard let visible = targetScreen?.visibleFrame else {
            center()
            return
        }
        let x = visible.midX - frame.width / 2
        let y = visible.midY - frame.height / 2
        setFrameOrigin(NSPoint(x: round(x), y: round(y)))
    }

    /// Positions the panel cleanly near the mouse cursor, clamped within the active display's visible frame.
    func positionNearCursor(margin: CGFloat = 14) {
        let mouseLoc = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main
        guard let visible = targetScreen?.visibleFrame else {
            center()
            return
        }
        var x = mouseLoc.x - frame.width * 0.25
        var y = mouseLoc.y - frame.height - 14

        // If below cursor overflows bottom, pop above cursor instead
        if y < visible.minY + margin {
            y = mouseLoc.y + 16
        }

        let maxX = max(visible.minX + margin, visible.maxX - frame.width - margin)
        let maxY = max(visible.minY + margin, visible.maxY - frame.height - margin)
        x = min(max(x, visible.minX + margin), maxX)
        y = min(max(y, visible.minY + margin), maxY)
        setFrameOrigin(NSPoint(x: round(x), y: round(y)))
    }
}
