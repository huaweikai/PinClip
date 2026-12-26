import AppKit
import CoreGraphics
import SwiftUI
import VisionKit

/// On-demand `ImageAnalyzer` service that stays warm across back-to-back captures
/// (typical latency: 80-250ms, zero PNG disk round-trip) and releases VisionKit's
/// ML resources automatically after 60s of idle time so idle RAM stays flat.
enum LiveTextAnalyzerService {
    private static let idleReleaseNanoseconds: UInt64 = 60 * 1_000_000_000

    @MainActor private static var sharedAnalyzer: ImageAnalyzer?
    @MainActor private static var inFlightCount: Int = 0
    @MainActor private static var idleReleaseTask: Task<Void, Never>?

    static var isSupported: Bool {
        ImageAnalyzer.isSupported
    }

    @MainActor
    private static func acquireAnalyzer() -> ImageAnalyzer {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        inFlightCount += 1
        if let existing = sharedAnalyzer {
            return existing
        }
        let created = ImageAnalyzer()
        sharedAnalyzer = created
        return created
    }

    @MainActor
    private static func releaseAnalyzerUse() {
        inFlightCount = max(0, inFlightCount - 1)
        guard inFlightCount == 0, sharedAnalyzer != nil else { return }
        idleReleaseTask?.cancel()
        idleReleaseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: idleReleaseNanoseconds)
            guard !Task.isCancelled, inFlightCount == 0 else { return }
            sharedAnalyzer = nil
            idleReleaseTask = nil
        }
    }

    static func analyze(cgImage: CGImage) async throws -> ImageAnalysis {
        let analyzer = await acquireAnalyzer()
        do {
            let config = ImageAnalyzer.Configuration([.text])
            let result = try await analyzer.analyze(cgImage, orientation: .up, configuration: config)
            await releaseAnalyzerUse()
            return result
        } catch {
            await releaseAnalyzerUse()
            throw error
        }
    }

    static func analyze(image: NSImage) async throws -> ImageAnalysis {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw NSError(
                domain: "PinClip.LiveText",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to extract CGImage for Live Text"]
            )
        }
        return try await analyze(cgImage: cgImage)
    }
}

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
/// 2. WeChat-style silent Live Text (`VisionKit.ImageAnalysisOverlayView` on supported Macs,
///    upgraded translucent-selection `CustomLiveTextOverlayNSView` fallback on unsupported Macs)
/// 3. Native 120fps `NSWindow.performDrag` + 14pt magnetic edge snap + double-click close on non-text areas
///    (or anywhere when holding Option).
struct PinLiveTextImageSurface: NSViewRepresentable {
    let image: NSImage
    let analysis: ImageAnalysis?
    let fallbackBlocks: [OcrBlock]?
    let liveTextEnabled: Bool
    let lockTextSelection: Bool
    let glowPadding: CGFloat
    let isChinese: Bool
    let handle: PinLiveTextHandle
    let onDoubleClick: () -> Void
    let onDragChanged: (Bool) -> Void
    var onCopyText: ((String) -> Void)? = nil

    func makeNSView(context: Context) -> PinLiveTextContainerView {
        let view = PinLiveTextContainerView(useVisionKit: LiveTextAnalyzerService.isSupported)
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
        view.setImage(image)
        view.setLiveTextEnabled(liveTextEnabled)
        view.setLockTextSelection(lockTextSelection)
        view.setAnalysis(analysis)
        view.setFallbackBlocks(fallbackBlocks)
    }
}

final class PinLiveTextContainerView: NSView, ImageAnalysisOverlayViewDelegate {
    private static let snapThreshold: CGFloat = 14

    var glowPadding: CGFloat = 18
    var isChinese: Bool = true {
        didSet { fallbackOverlay?.isChinese = isChinese }
    }
    var onDoubleClick: (() -> Void)?
    var onDragChanged: ((Bool) -> Void)?
    var onCopyText: ((String) -> Void)? {
        didSet { fallbackOverlay?.onCopyText = onCopyText }
    }

    private let imageView = NSImageView()
    private var visionOverlay: ImageAnalysisOverlayView?
    private var fallbackOverlay: CustomLiveTextOverlayNSView?
    private var liveTextEnabled: Bool = true
    private var lockTextSelection: Bool = false
    private weak var currentImage: NSImage?
    private var currentAnalysisId: ObjectIdentifier?

    init(useVisionKit: Bool) {
        super.init(frame: .zero)
        wantsLayer = true

        imageView.imageScaling = .scaleAxesIndependently
        imageView.imageAlignment = .alignCenter
        imageView.animates = false
        imageView.unregisterDraggedTypes()
        addSubview(imageView)

        if useVisionKit {
            let overlay = ImageAnalysisOverlayView()
            overlay.delegate = self
            overlay.trackingImageView = imageView
            overlay.preferredInteractionTypes = [.textSelection]
            overlay.isSupplementaryInterfaceHidden = true
            overlay.selectableItemsHighlighted = false
            addSubview(overlay)
            self.visionOverlay = overlay
        } else {
            installFallbackOverlay()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func layout() {
        super.layout()
        imageView.frame = bounds
        visionOverlay?.frame = bounds
        visionOverlay?.setContentsRectNeedsUpdate()
        fallbackOverlay?.frame = bounds
        fallbackOverlay?.imageRect = bounds
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            teardown()
        }
    }

    func teardown() {
        visionOverlay?.analysis = nil
        visionOverlay?.trackingImageView = nil
        visionOverlay?.delegate = nil
        fallbackOverlay?.blocks = []
        fallbackOverlay?.onCopyText = nil
        fallbackOverlay?.onBlankAreaMouseDown = nil
        onDoubleClick = nil
        onDragChanged = nil
        onCopyText = nil
        imageView.image = nil
        currentImage = nil
        currentAnalysisId = nil
    }

    func setImage(_ image: NSImage) {
        if currentImage !== image {
            currentImage = image
            imageView.image = image
            visionOverlay?.setContentsRectNeedsUpdate()
        }
    }

    func setLiveTextEnabled(_ enabled: Bool) {
        guard liveTextEnabled != enabled else { return }
        liveTextEnabled = enabled
        visionOverlay?.isHidden = !enabled
        fallbackOverlay?.isHidden = !enabled
        if !enabled {
            resetSelection()
        }
    }

    func setLockTextSelection(_ locked: Bool) {
        guard lockTextSelection != locked else { return }
        lockTextSelection = locked
        fallbackOverlay?.lockTextSelection = locked
    }

    func setAnalysis(_ analysis: ImageAnalysis?) {
        guard let visionOverlay else { return }
        let newId = analysis.map { ObjectIdentifier($0) }
        guard newId != currentAnalysisId else { return }
        currentAnalysisId = newId
        visionOverlay.analysis = analysis
        visionOverlay.isSupplementaryInterfaceHidden = true
        visionOverlay.selectableItemsHighlighted = false
        visionOverlay.setContentsRectNeedsUpdate()
    }

    private func installFallbackOverlay() {
        let overlay = CustomLiveTextOverlayNSView(frame: bounds)
        overlay.imageRect = bounds
        overlay.isHidden = !liveTextEnabled
        overlay.isChinese = isChinese
        overlay.lockTextSelection = lockTextSelection
        overlay.onCopyText = onCopyText
        overlay.onBlankAreaMouseDown = { [weak self] event in
            self?.handleBlankAreaMouseDown(with: event)
        }
        addSubview(overlay)
        fallbackOverlay = overlay
    }

    func setFallbackBlocks(_ blocks: [OcrBlock]?) {
        guard let blocks else { return }
        if fallbackOverlay == nil {
            visionOverlay?.analysis = nil
            visionOverlay?.trackingImageView = nil
            visionOverlay?.delegate = nil
            visionOverlay?.removeFromSuperview()
            visionOverlay = nil
            currentAnalysisId = nil
            installFallbackOverlay()
        }
        fallbackOverlay?.blocks = blocks
    }

    var hasActiveTextSelection: Bool {
        guard liveTextEnabled else { return false }
        if let visionOverlay {
            return visionOverlay.hasActiveTextSelection
        }
        return fallbackOverlay?.hasActiveSelection ?? false
    }

    func resetSelection() {
        visionOverlay?.resetSelection()
        fallbackOverlay?.clearSelection()
    }

    func selectAllText() {
        if let fallbackOverlay, liveTextEnabled {
            fallbackOverlay.selectAll(nil)
        }
    }

    @discardableResult
    func copySelectedText() -> Bool {
        guard liveTextEnabled else { return false }
        if let visionOverlay, visionOverlay.hasActiveTextSelection {
            if #available(macOS 14.0, *) {
                let text = visionOverlay.selectedText
                if !text.isEmpty {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(text, forType: .string)
                    PinMotion.haptic(.generic)
                    onCopyText?(text)
                    return true
                }
            }
            if NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) {
                PinMotion.haptic(.generic)
                onCopyText?("")
                return true
            }
            return false
        }
        if let fallbackOverlay, fallbackOverlay.hasActiveSelection {
            fallbackOverlay.copy(nil)
            return true
        }
        return false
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
        let localPt = convert(point, from: superview)

        // Holding Option forces window dragging anywhere on the image, even over dense text.
        if NSEvent.modifierFlags.contains(.option) {
            return self
        }

        guard liveTextEnabled else {
            return self
        }

        if let visionOverlay, !visionOverlay.isHidden {
            if lockTextSelection {
                return visionOverlay.hitTest(localPt) ?? visionOverlay
            }
            let ptInOverlay = visionOverlay.convert(localPt, from: self)
            // Route to VisionKit when pointing at recognized text (gives native I-beam cursor,
            // drag-selection across lines, double-click word select, and native Copy context menu).
            // Route non-text areas to `self` for 120fps window drag + double-click close.
            if visionOverlay.hasText(at: ptInOverlay) {
                return visionOverlay.hitTest(localPt) ?? visionOverlay
            }
            return self
        }

        if let fallbackOverlay, !fallbackOverlay.isHidden {
            return fallbackOverlay
        }

        return self
    }

    override func mouseDown(with event: NSEvent) {
        handleBlankAreaMouseDown(with: event)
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

    // MARK: - ImageAnalysisOverlayViewDelegate

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    func overlayView(
        _ overlayView: ImageAnalysisOverlayView,
        shouldBeginAt point: CGPoint,
        forAnalysisType analysisType: ImageAnalysisOverlayView.InteractionTypes
    ) -> Bool {
        liveTextEnabled && !NSEvent.modifierFlags.contains(.option)
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldHandleKeyDownEvent event: NSEvent) -> Bool {
        true
    }
}
