import AppKit

/// Tiny always-interactive floating child capsule attached to the top-right corner of a
/// click-through Pin window. While the parent Pin panel has `ignoresMouseEvents = true`
/// so clicks pass straight through the content body, this child panel stays clickable
/// so the user can always unlock click-through or close the Pin in one click.
final class PinClickThroughControlPanel {
    private static let pillSize = NSSize(width: 62, height: 28)

    private weak var parentWindow: NSWindow?
    private var panel: NSPanel?
    private let onUnlock: () -> Void
    private let onClose: () -> Void

    init(
        locale: ThemeLocaleService,
        onUnlock: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.onUnlock = onUnlock
        self.onClose = onClose

        let p = ClickThroughPillPanel(
            contentRect: NSRect(origin: .zero, size: Self.pillSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.ignoresMouseEvents = false
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false

        let content = PinClickThroughPillView(
            frame: NSRect(origin: .zero, size: Self.pillSize),
            locale: locale,
            onUnlock: onUnlock,
            onClose: onClose
        )
        p.contentView = content
        self.panel = p
    }

    deinit {
        detach()
    }

    func attach(to parent: NSWindow, insetTopRight: CGPoint) {
        guard let panel else { return }
        detach()
        parentWindow = parent
        reposition(relativeTo: parent, insetTopRight: insetTopRight)
        parent.addChildWindow(panel, ordered: .above)
        panel.orderFrontRegardless()
    }

    func reposition(relativeTo parent: NSWindow, insetTopRight: CGPoint) {
        guard let panel else { return }
        let pf = parent.frame
        let origin = NSPoint(
            x: round(pf.maxX - insetTopRight.x - Self.pillSize.width),
            y: round(pf.maxY - insetTopRight.y - Self.pillSize.height)
        )
        panel.setFrame(NSRect(origin: origin, size: Self.pillSize), display: true)
    }

    func setHidden(_ hidden: Bool) {
        guard let panel else { return }
        if hidden {
            panel.orderOut(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    func detach() {
        if let panel {
            if let parent = parentWindow {
                parent.removeChildWindow(panel)
            }
            panel.orderOut(nil)
            panel.close()
        }
        parentWindow = nil
    }
}

private final class ClickThroughPillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class PinClickThroughPillView: NSView {
    private let onUnlock: () -> Void
    private let onClose: () -> Void

    init(
        frame: NSRect,
        locale: ThemeLocaleService,
        onUnlock: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.onUnlock = onUnlock
        self.onClose = onClose
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = frame.height / 2
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor(srgbRed: 0.08, green: 0.10, blue: 0.15, alpha: 0.88).cgColor
        layer?.borderWidth = 1.0
        layer?.borderColor = DesignTokens.Aurora.mid.cgColor(isDark: true)

        let unlockBtn = NSButton(frame: NSRect(x: 6, y: 2, width: 24, height: 24))
        unlockBtn.isBordered = false
        unlockBtn.bezelStyle = .regularSquare
        unlockBtn.image = NSImage(systemSymbolName: PinClipIcons.clickThrough, accessibilityDescription: locale.str(L10n.Pin.unlockClickThrough))
        unlockBtn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        unlockBtn.contentTintColor = DesignTokens.Aurora.start.dynamic
        unlockBtn.toolTip = locale.str(L10n.Pin.unlockClickThrough)
        unlockBtn.target = self
        unlockBtn.action = #selector(handleUnlock)
        addSubview(unlockBtn)

        let div = NSView(frame: NSRect(x: 31, y: 8, width: 1, height: 12))
        div.wantsLayer = true
        div.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.24).cgColor
        addSubview(div)

        let closeBtn = NSButton(frame: NSRect(x: 34, y: 2, width: 22, height: 24))
        closeBtn.isBordered = false
        closeBtn.bezelStyle = .regularSquare
        closeBtn.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: locale.str(L10n.Pin.close))
        closeBtn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        closeBtn.contentTintColor = NSColor.systemRed.withAlphaComponent(0.92)
        closeBtn.toolTip = locale.str(L10n.Pin.close)
        closeBtn.target = self
        closeBtn.action = #selector(handleClose)
        addSubview(closeBtn)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    @objc private func handleUnlock() {
        onUnlock()
    }

    @objc private func handleClose() {
        onClose()
    }
}
