import AppKit
import CoreGraphics
import SwiftUI

/// Weakly-bridged runtime handle allowing `PinViewModel` / `PinPanelController`
/// to query active text selection or reset it without retaining the NSView.
final class PinLiveTextHandle {
    fileprivate weak var container: PinLiveTextContainerView?

    var hasActiveTextSelection: Bool {
        container?.hasActiveTextSelection ?? false
    }

    func resetSelection() {
        container?.resetSelection()
    }

    func selectAllText() {
        container?.selectAllText()
    }

    @discardableResult
    func copySelectedText() -> Bool {
        container?.copySelectedText() ?? false
    }
}

/// Unified Pin image surface combining:
/// 1. Crisp `NSImageView` rendering
/// 2. Silent Live Text using the shared OCR engine and an AppKit selection overlay
/// 3. Native 120fps `NSWindow.performDrag` + 14pt magnetic edge snap + double-click close on non-text areas
///    (or anywhere when holding Option).
struct PinLiveTextImageSurface: NSViewRepresentable {
    let image: NSImage
    let blocks: [OcrBlock]
    let liveTextEnabled: Bool
    let lockTextSelection: Bool
    let glowPadding: CGFloat
    let isChinese: Bool
    let handle: PinLiveTextHandle
    let onDoubleClick: () -> Void
    let onDragChanged: (Bool) -> Void
    var onCopyText: ((String) -> Void)? = nil
    var appendContextMenuItems: ((NSMenu) -> Void)? = nil

    func makeNSView(context: Context) -> PinLiveTextContainerView {
        let view = PinLiveTextContainerView(frame: .zero)
        handle.container = view
        apply(to: view)
        return view
    }

    func updateNSView(_ nsView: PinLiveTextContainerView, context: Context) {
        handle.container = nsView
        apply(to: nsView)
    }

    static func dismantleNSView(_ nsView: PinLiveTextContainerView, coordinator: ()) {
        nsView.teardown()
    }

    private func apply(to view: PinLiveTextContainerView) {
        view.glowPadding = glowPadding
        view.isChinese = isChinese
        view.onDoubleClick = onDoubleClick
        view.onDragChanged = onDragChanged
        view.onCopyText = onCopyText
        view.appendContextMenuItems = appendContextMenuItems
        view.setImage(image)
        view.setLiveTextEnabled(liveTextEnabled)
        view.setLockTextSelection(lockTextSelection)
        view.setBlocks(blocks)
    }
}

final class PinLiveTextContainerView: NSView {
    private static let snapThreshold: CGFloat = 14

    var glowPadding: CGFloat = 18
    var isChinese: Bool = true {
        didSet { textOverlay.isChinese = isChinese }
    }
    var onDoubleClick: (() -> Void)?
    var onDragChanged: ((Bool) -> Void)?
    var onCopyText: ((String) -> Void)? {
        didSet { textOverlay.onCopyText = onCopyText }
    }
    var appendContextMenuItems: ((NSMenu) -> Void)? {
        didSet { textOverlay.appendContextMenuItems = appendContextMenuItems }
    }

    private let imageView = NSImageView()
    private let textOverlay = CustomLiveTextOverlayNSView(frame: .zero)
    private var liveTextEnabled: Bool = true
    private weak var currentImage: NSImage?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        imageView.imageScaling = .scaleAxesIndependently
        imageView.imageAlignment = .alignCenter
        imageView.animates = false
        imageView.unregisterDraggedTypes()
        addSubview(imageView)

        addSubview(textOverlay)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func layout() {
        super.layout()
        imageView.frame = bounds
        textOverlay.frame = bounds
        textOverlay.imageRect = bounds
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            teardown()
        }
    }

    func teardown() {
        textOverlay.blocks = []
        textOverlay.onCopyText = nil
        textOverlay.onBlankAreaMouseDown = nil
        onDoubleClick = nil
        onDragChanged = nil
        onCopyText = nil
        imageView.image = nil
        currentImage = nil
    }

    func setImage(_ image: NSImage) {
        if currentImage !== image {
            currentImage = image
            imageView.image = image
        }
    }

    func setLiveTextEnabled(_ enabled: Bool) {
        guard liveTextEnabled != enabled else { return }
        liveTextEnabled = enabled
        textOverlay.isHidden = !enabled
        if !enabled {
            resetSelection()
        }
    }

    func setLockTextSelection(_ locked: Bool) {
        textOverlay.lockTextSelection = locked
    }

    func setBlocks(_ blocks: [OcrBlock]) {
        textOverlay.onBlankAreaMouseDown = { [weak self] event in
            self?.handleBlankAreaMouseDown(with: event)
        }
        textOverlay.blocks = blocks
    }

    var hasActiveTextSelection: Bool {
        liveTextEnabled && textOverlay.hasActiveSelection
    }

    func resetSelection() {
        textOverlay.clearSelection()
    }

    func selectAllText() {
        if liveTextEnabled {
            textOverlay.selectAll(nil)
        }
    }

    @discardableResult
    func copySelectedText() -> Bool {
        guard hasActiveTextSelection else { return false }
        textOverlay.copy(nil)
        return true
    }

    // MARK: - Seamless Text Selection vs Window Drag Hit-Testing

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override var mouseDownCanMoveWindow: Bool {
        false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(convert(point, from: superview)) else { return nil }

        // Option forces window dragging even over dense text.
        if !liveTextEnabled || NSEvent.modifierFlags.contains(.option) {
            return self
        }
        return textOverlay
    }

    override func mouseDown(with event: NSEvent) {
        handleBlankAreaMouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let appendContextMenuItems else { return nil }
        let menu = NSMenu()
        appendContextMenuItems(menu)
        return menu.items.isEmpty ? nil : menu
    }

    private func handleBlankAreaMouseDown(with event: NSEvent) {
        if hasActiveTextSelection {
            resetSelection()
        }
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        guard let window else { return }
        let startOrigin = window.frame.origin
        onDragChanged?(true)
        window.performDrag(with: event)
        let moved = hypot(window.frame.origin.x - startOrigin.x, window.frame.origin.y - startOrigin.y)
        if moved >= 1.0 {
            snapToScreenEdgesIfNeeded(window: window)
        }
        onDragChanged?(false)
    }

    private func snapToScreenEdgesIfNeeded(window: NSWindow) {
        let screen = window.screen
            ?? NSScreen.screens.first(where: { $0.frame.intersects(window.frame) })
            ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }

        var origin = window.frame.origin
        let contentMinX = origin.x + glowPadding
        let contentMaxX = origin.x + window.frame.width - glowPadding
        let contentMinY = origin.y + glowPadding
        let contentMaxY = origin.y + window.frame.height - glowPadding

        var didSnap = false
        if abs(contentMinX - visible.minX) <= Self.snapThreshold {
            origin.x = visible.minX - glowPadding
            didSnap = true
        } else if abs(contentMaxX - visible.maxX) <= Self.snapThreshold {
            origin.x = visible.maxX - window.frame.width + glowPadding
            didSnap = true
        }

        if abs(contentMinY - visible.minY) <= Self.snapThreshold {
            origin.y = visible.minY - glowPadding
            didSnap = true
        } else if abs(contentMaxY - visible.maxY) <= Self.snapThreshold {
            origin.y = visible.maxY - window.frame.height + glowPadding
            didSnap = true
        }

        if didSnap {
            PinMotion.haptic(.alignment)
            let snapped = NSRect(origin: NSPoint(x: round(origin.x), y: round(origin.y)), size: window.frame.size)
            window.setFrame(snapped, display: true, animate: PinMotion.allowsTransform)
        }
    }
}
