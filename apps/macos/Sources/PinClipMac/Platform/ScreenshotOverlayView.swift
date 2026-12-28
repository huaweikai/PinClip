import AppKit
import Carbon
import CoreGraphics
import QuartzCore

struct ScreenshotCapturePayload {
    let rect: CGRect
    let annotations: [AnnotationItem]
    let mosaicImage: CGImage?
    let beautify: Bool
    let beautifyPreset: BeautifyPreset
}

enum ScreenshotOverlayAction {
    case pin(ScreenshotCapturePayload)
    case ocr(ScreenshotCapturePayload)
    case ocrTable(ScreenshotCapturePayload, PinTableExportFormat)
    case qr(ScreenshotCapturePayload)
    case translate(ScreenshotCapturePayload)
    case record(CGRect)
    case scroll(CGRect)
    case save(ScreenshotCapturePayload)
    case copy(ScreenshotCapturePayload)
    case copyColor(String)
    case copyMeasurement(String)
    case delayCapture(Int)
    case cancel
}

/// Full-screen borderless overlay panel rendered above all apps & spaces (`level = .screenSaver`).
final class ScreenshotOverlayPanel: NSPanel {
    init(screenFrame: NSRect) {
        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        backgroundColor = .clear
        isOpaque = true
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func performClose(_ sender: Any?) {
        close()
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(performClose(_:)) {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }
}

/// Pure AppKit + CoreGraphics 120fps frozen screenshot selection & inline annotation view:
/// - Freezes the active screen immediately
/// - Auto-highlights Z-ordered windows on hover (single click snaps to window)
/// - Drag to freeform select, drag handles to resize, drag interior to move
/// - Live 11x9 pixel magnifier loupe + Hex color sampler (`C` to copy hex)
/// - PixPin-style integrated frosted HUD toolbar (Rect/Arrow/Pen/Mosaic/Text + Undo/Redo + Pin/Translate/Save/Copy)
///   plus dynamic secondary color & stroke style pill
final class ScreenshotOverlayNSView: NSView, NSTextFieldDelegate {
    private enum Phase {
        case hovering
        case draggingNew(anchor: CGPoint, current: CGPoint)
        case selected(CGRect)
        case movingSelection(initialRect: CGRect, startPt: CGPoint)
        case resizingSelection(initialRect: CGRect, handle: ResizeHandle, startPt: CGPoint)
        case drawingAnnotation(rect: CGRect, tool: AnnotationTool, startPt: CGPoint, points: [CGPoint])
    }

    private enum ResizeHandle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    private enum AnnotationDragMode {
        case moving
        case resizing(ResizeHandle)
    }

    private struct AnnotationDragState {
        let index: Int
        let initial: AnnotationItem
        let initialBounds: CGRect
        let startPt: CGPoint
        let mode: AnnotationDragMode
    }

    private let snapshot: FrozenScreenSnapshot
    private let isChinese: Bool
    private let autoTranslateMode: Bool
    private let lastRegion: CGRect?
    private let client: PinClipClient
    private let onAction: (ScreenshotOverlayAction) -> Void

    // Tiny reusable 1x1 RGBA scratch buffer (4 bytes) for O(1) color sampling under magnifier,
    // avoiding a full-screen 35-60 MB CPU copy via CGDataProviderCopyData.
    private var samplePixelBuf: [UInt8] = [0, 0, 0, 0]
    private let sampleColorSpace = CGColorSpaceCreateDeviceRGB()

    // Selection & hover state
    private var phase: Phase = .hovering
    private var cursorPt: CGPoint = .zero
    private var hoveredCandidate: WindowSnapCandidate?
    private var pendingClickDownPt: CGPoint?
    private var pendingClickCandidate: WindowSnapCandidate?
    private var trackingAreaRef: NSTrackingArea?

    private enum ColorSampleFormat: CaseIterable {
        case hex
        case rgb
        case hsl

        func next() -> ColorSampleFormat {
            switch self {
            case .hex: return .rgb
            case .rgb: return .hsl
            case .hsl: return .hex
            }
        }
    }

    // Inline annotation state (view-point top-left coordinates)
    private var activeTool: AnnotationTool? = nil
    private var activeColorIndex: Int = 0
    private var activeStrokeIndex: Int = 1
    private var committedAnnotations: [AnnotationItem] = []
    private var redoAnnotations: [AnnotationItem] = []
    private var activePreviewAnnotation: AnnotationItem?
    private var selectedAnnotationIndex: Int?
    private var annotationDrag: AnnotationDragState?
    private var isPrivacyScanning = false
    private var privacyToastHideWork: DispatchWorkItem?
    private var cachedPrivacyRect: CGRect?
    private var privacySelectionID: UInt64?
    private var solidPrivacyMasks = false
    private var hidesPrivacyMasksInPreview = false
    private var cachedMosaicImage: CGImage?
    private var isBeautifyEnabled: Bool = false
    private var beautifyPreset: BeautifyPreset = BeautifyPreset.lastSelected
    private var colorSampleFormat: ColorSampleFormat = .hex
    private var wasShiftPressed: Bool = false

    // Pixel ruler measurement mode (toggled via `D` in hovering phase)
    private var isRulerMode: Bool = false
    private var rulerStartPt: CGPoint?
    private var rulerEndPt: CGPoint?
    private var isDraggingRuler: Bool = false

    // Inline native text field when `.text` tool is used or double-clicking existing text
    private weak var inlineTextField: NSTextField?
    private var inlineTextOrigin: CGPoint?
    private var editingTextAnnotationIndex: Int?
    private var editingTextColor: NSColor?
    private var editingTextFontSize: CGFloat?
    private var isCancellingInlineText = false

    // Zero-backing-store layered subviews (avoids a duplicate 35-60 MB full-screen CABackingStore):
    // 1. frozenImageView: non-flipped CALayer displaying snapshot.image IOSurface directly on GPU
    // 2. annotationView: sized strictly to cutoutRect, hidden & 0x0 when there are no annotations
    // 3. chromeHostView: vector CAShapeLayers (dim mask, selection border, 8 resize handles)
    // 4. badgeView / hintBannerView / loupeView: tiny floating chrome pills (~0.4 MB total)
    private let frozenImageView = PassThroughFrozenImageView()
    private let annotationView = PassThroughAnnotationView()
    private let chromeHostView = PassThroughFlippedView()
    private let dimLayer = CAShapeLayer()
    private let selectionGradientLayer = CAGradientLayer()
    private let selectionBorderLayer = CAShapeLayer()
    private let handlesLayer = CAShapeLayer()
    private let annotationOutlineLayer = CAShapeLayer()
    private let annotationHandleLayer = CAShapeLayer()
    private let rulerGuideLayer = CAShapeLayer()
    private let rulerLineLayer = CAShapeLayer()
    private let flashLayer = CALayer()
    private let badgeView = PassThroughBadgeView()
    private let hintBannerView = PassThroughHintBannerView()
    private let privacyToastView = PassThroughHintBannerView()
    private let loupeView = PassThroughLoupeView()

    // Floating frosted HUD toolbars shown in `.selected` phase
    private let actionBar = NSVisualEffectView()
    private let styleBar = NSVisualEffectView()
    private let toolIndicatorHost = PassThroughUnflippedView()
    private let strokeIndicatorHost = PassThroughUnflippedView()
    private let toolIndicator = AuroraIndicatorLayer(style: .pill)
    private let strokeIndicator = AuroraIndicatorLayer(style: .pill)
    private var toolButtons: [AnnotationTool: NSButton] = [:]
    private var undoButton: NSButton!
    private var redoButton: NSButton!
    private var privacyButton: NSButton!
    private var beautifyButton: NSButton!
    private var colorButtons: [NSButton] = []
    private var strokeButtons: [NSButton] = []

    private var didPlayEntrance = false
    private var isFinishing = false
    private var wasActionBarVisible = false
    private var wasStyleBarVisible = false

    private var activeColor: NSColor {
        let palette = DesignTokens.annotationPalette
        return palette[min(max(activeColorIndex, 0), palette.count - 1)]
    }

    private var activeStrokeWidth: CGFloat {
        let presets = DesignTokens.strokePresets
        return presets[min(max(activeStrokeIndex, 0), presets.count - 1)].width
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            privacyToastHideWork?.cancel()
            privacyToastHideWork = nil
            clearPrivacyCache()
            cancelInlineTextInput()
            dimLayer.removeAllAnimations()
            selectionBorderLayer.removeAllAnimations()
            flashLayer.removeAllAnimations()
            rulerLineLayer.path = nil
            rulerGuideLayer.path = nil
            toolIndicator.removeFromSuperlayer()
            strokeIndicator.removeFromSuperlayer()
            frozenImageView.clearImage()
            annotationView.clear()
            loupeView.clear()
            cachedMosaicImage = nil
            NSCursor.arrow.set()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && !didPlayEntrance {
            didPlayEntrance = true
            playEntranceAnimation()
        }
    }

    private func playEntranceAnimation() {
        guard PinMotion.allowsFade else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.0
        fade.toValue = 1.0
        fade.duration = DesignTokens.Motion.Duration.fast
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        dimLayer.opacity = 1.0
        dimLayer.add(fade, forKey: "scrim.in")
    }

    init(
        frame: NSRect,
        snapshot: FrozenScreenSnapshot,
        isChinese: Bool,
        autoTranslateMode: Bool,
        lastRegion: CGRect? = nil,
        initialSelection: CGRect? = nil,
        client: PinClipClient,
        onAction: @escaping (ScreenshotOverlayAction) -> Void
    ) {
        self.snapshot = snapshot
        self.isChinese = isChinese
        self.autoTranslateMode = autoTranslateMode
        self.lastRegion = lastRegion
        self.client = client
        self.onAction = onAction

        super.init(frame: frame)
        wantsLayer = true
        setupLayeredOverlay()
        setupActionBar()
        setupStyleBar()

        // Seed initial cursor position immediately so hover highlight appears without waiting for first move
        let screenOrigin = snapshot.screen.frame.origin
        let mouseGlobal = NSEvent.mouseLocation
        let localX = mouseGlobal.x - screenOrigin.x
        let localY = snapshot.screen.frame.height - (mouseGlobal.y - screenOrigin.y)
        cursorPt = CGPoint(x: localX, y: localY)
        hoveredCandidate = hitWindowCandidate(at: cursorPt)
        if let initial = initialSelection, initial.width >= 6, initial.height >= 6 {
            finalizeSelection(initial)
        } else {
            refreshOverlayLayers()
        }
    }

    private func setupLayeredOverlay() {
        frozenImageView.frame = bounds
        frozenImageView.autoresizingMask = [.width, .height]
        addSubview(frozenImageView)
        frozenImageView.setImage(snapshot.image)

        annotationView.frame = .zero
        annotationView.isHidden = true
        addSubview(annotationView)

        chromeHostView.frame = bounds
        chromeHostView.autoresizingMask = [.width, .height]
        chromeHostView.wantsLayer = true
        addSubview(chromeHostView)
        let isDark = ThemeColor.isDark(effectiveAppearance)
        let dimAlpha: CGFloat = isDark ? 0.45 : 0.35

        dimLayer.frame = bounds
        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = NSColor.black.withAlphaComponent(dimAlpha).cgColor
        chromeHostView.layer?.addSublayer(dimLayer)

        selectionGradientLayer.frame = bounds
        selectionGradientLayer.startPoint = CGPoint(x: 0, y: 0)
        selectionGradientLayer.endPoint = CGPoint(x: 1, y: 1)
        selectionGradientLayer.colors = DesignTokens.Aurora.gradientCGColors(isDark: true)

        selectionBorderLayer.frame = bounds
        selectionBorderLayer.fillColor = nil
        selectionBorderLayer.strokeColor = NSColor.white.cgColor
        selectionBorderLayer.lineWidth = 1.75
        selectionGradientLayer.mask = selectionBorderLayer
        chromeHostView.layer?.addSublayer(selectionGradientLayer)

        handlesLayer.frame = bounds
        handlesLayer.fillColor = NSColor.white.cgColor
        handlesLayer.strokeColor = DesignTokens.Aurora.mid.cgColor(isDark: true)
        handlesLayer.lineWidth = 1.5
        handlesLayer.shadowColor = NSColor.black.cgColor
        handlesLayer.shadowOpacity = 0.35
        handlesLayer.shadowRadius = 2
        handlesLayer.shadowOffset = CGSize(width: 0, height: 1)
        chromeHostView.layer?.addSublayer(handlesLayer)

        let annotationAccent = NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 1).cgColor
        annotationOutlineLayer.frame = bounds
        annotationOutlineLayer.fillColor = nil
        annotationOutlineLayer.strokeColor = annotationAccent
        annotationOutlineLayer.lineWidth = 1.2
        annotationOutlineLayer.lineDashPattern = [4, 3]
        chromeHostView.layer?.addSublayer(annotationOutlineLayer)

        annotationHandleLayer.frame = bounds
        annotationHandleLayer.fillColor = NSColor.white.cgColor
        annotationHandleLayer.strokeColor = annotationAccent
        annotationHandleLayer.lineWidth = 1.4
        chromeHostView.layer?.addSublayer(annotationHandleLayer)

        rulerGuideLayer.frame = bounds
        rulerGuideLayer.fillColor = nil
        rulerGuideLayer.strokeColor = DesignTokens.Aurora.start.cgColor(isDark: true).copy(alpha: 0.65)
        rulerGuideLayer.lineWidth = 1.1
        rulerGuideLayer.lineDashPattern = [4, 3]
        chromeHostView.layer?.addSublayer(rulerGuideLayer)

        rulerLineLayer.frame = bounds
        rulerLineLayer.fillColor = DesignTokens.Aurora.start.cgColor(isDark: true)
        rulerLineLayer.strokeColor = DesignTokens.Aurora.start.cgColor(isDark: true)
        rulerLineLayer.lineWidth = 1.8
        rulerLineLayer.lineCap = .round
        rulerLineLayer.shadowColor = NSColor.black.cgColor
        rulerLineLayer.shadowOpacity = 0.45
        rulerLineLayer.shadowRadius = 2
        rulerLineLayer.shadowOffset = CGSize(width: 0, height: 1)
        chromeHostView.layer?.addSublayer(rulerLineLayer)

        flashLayer.backgroundColor = NSColor.white.cgColor
        flashLayer.opacity = 0
        flashLayer.isHidden = true
        chromeHostView.layer?.addSublayer(flashLayer)

        badgeView.isHidden = true
        addSubview(badgeView)

        refreshHintBannerText()
        addSubview(hintBannerView)

        privacyToastView.isHidden = true
        addSubview(privacyToastView)

        loupeView.isHidden = true
        addSubview(loupeView)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimLayer.frame = bounds
        selectionGradientLayer.frame = bounds
        selectionBorderLayer.frame = bounds
        handlesLayer.frame = bounds
        annotationOutlineLayer.frame = bounds
        annotationHandleLayer.frame = bounds
        CATransaction.commit()
        refreshOverlayLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    // MARK: - Integrated Frosted HUD Toolbar & Style Bar

    private func configureHudBar(_ bar: NSVisualEffectView, cornerRadius: CGFloat) {
        bar.appearance = NSAppearance(named: .darkAqua)
        bar.material = .hudWindow
        bar.blendingMode = .withinWindow
        bar.state = .active
        bar.wantsLayer = true
        bar.layer?.cornerRadius = cornerRadius
        bar.layer?.cornerCurve = .continuous
        bar.layer?.borderWidth = 0.75
        bar.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        bar.isHidden = true
    }

    private func makeDivider(x: CGFloat, y: CGFloat, height: CGFloat) -> NSView {
        let div = NSView(frame: NSRect(x: x, y: y, width: 1, height: height))
        div.wantsLayer = true
        div.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        return div
    }

    private func makeIconButton(
        symbol: String,
        tooltip: String,
        tint: NSColor = NSColor.white.withAlphaComponent(0.92),
        tag: Int = 0,
        selector: Selector
    ) -> NSButton {
        let btn = NSButton()
        btn.bezelStyle = .rounded
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        btn.target = self
        btn.action = selector
        btn.tag = tag
        btn.toolTip = tooltip
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        btn.imagePosition = .imageOnly
        btn.contentTintColor = tint
        btn.title = ""
        return btn
    }

    private func setupActionBar() {
        configureHudBar(actionBar, cornerRadius: 10)
        toolIndicatorHost.wantsLayer = true
        toolIndicatorHost.autoresizingMask = [.width, .height]
        actionBar.addSubview(toolIndicatorHost)
        var xCursor: CGFloat = 6

        // 1. Inline annotation tools: Rect, Arrow, Pen, Mosaic, Text, Step Badge, Spotlight, Ellipse, Line, Highlighter
        let toolSpecs: [(tool: AnnotationTool, icon: String, tip: L10nText, tag: Int)] = [
            (.rect, PinClipIcons.toolRect, L10n.Editor.toolRect, 0),
            (.arrow, PinClipIcons.toolArrow, L10n.Editor.toolArrow, 1),
            (.pen, PinClipIcons.toolPen, L10n.Editor.toolPen, 2),
            (.mosaic, PinClipIcons.toolMosaic, L10n.Editor.toolMosaic, 3),
            (.text, PinClipIcons.toolText, L10n.Editor.toolText, 4),
            (.step, PinClipIcons.toolStep, L10n.Editor.toolStep, 5),
            (.spotlight, PinClipIcons.toolSpotlight, L10n.Editor.toolSpotlight, 6),
            (.ellipse, PinClipIcons.toolEllipse, L10n.Editor.toolEllipse, 7),
            (.line, PinClipIcons.toolLine, L10n.Editor.toolLine, 8),
            (.highlighter, PinClipIcons.toolHighlighter, L10n.Editor.toolHighlighter, 9)
        ]

        for spec in toolSpecs {
            let btn = makeIconButton(
                symbol: spec.icon,
                tooltip: spec.tip.resolve(isChinese: isChinese),
                tag: spec.tag,
                selector: #selector(tapAnnotationTool(_:))
            )
            btn.frame = NSRect(x: xCursor, y: 5, width: 28, height: 28)
            actionBar.addSubview(btn)
            toolButtons[spec.tool] = btn
            xCursor += 30
        }

        // Divider 1
        xCursor += 3
        actionBar.addSubview(makeDivider(x: xCursor, y: 9, height: 20))
        xCursor += 7

        // 2. Undo / Redo
        undoButton = makeIconButton(
            symbol: PinClipIcons.undo,
            tooltip: L10n.Editor.undo.resolve(isChinese: isChinese),
            selector: #selector(tapUndo)
        )
        undoButton.frame = NSRect(x: xCursor, y: 5, width: 26, height: 28)
        actionBar.addSubview(undoButton)
        xCursor += 28

        redoButton = makeIconButton(
            symbol: PinClipIcons.redo,
            tooltip: L10n.Editor.redo.resolve(isChinese: isChinese),
            selector: #selector(tapRedo)
        )
        redoButton.frame = NSRect(x: xCursor, y: 5, width: 26, height: 28)
        actionBar.addSubview(redoButton)
        xCursor += 28

        // Divider 2
        xCursor += 3
        actionBar.addSubview(makeDivider(x: xCursor, y: 9, height: 20))
        xCursor += 7

        // 2.5 Beautify frame toggle (right-click for style presets) & QR code scan icon buttons
        let beauBtn = RightClickIconButton()
        beauBtn.bezelStyle = .rounded
        beauBtn.isBordered = false
        beauBtn.wantsLayer = true
        beauBtn.layer?.cornerRadius = 6
        beauBtn.target = self
        beauBtn.action = #selector(tapBeautify)
        beauBtn.toolTip = L10n.Capture.actionBeautify.resolve(isChinese: isChinese)
        beauBtn.image = NSImage(systemSymbolName: PinClipIcons.beautify, accessibilityDescription: beauBtn.toolTip)
        beauBtn.imagePosition = .imageOnly
        beauBtn.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        beauBtn.title = ""
        beauBtn.onRightClick = { [weak self] event in
            self?.showBeautifyPresetMenu(from: event)
        }
        beautifyButton = beauBtn
        beautifyButton.frame = NSRect(x: xCursor, y: 5, width: 26, height: 28)
        actionBar.addSubview(beautifyButton)
        xCursor += 28

        let qrBtn = makeIconButton(
            symbol: PinClipIcons.qrCode,
            tooltip: L10n.Capture.actionQr.resolve(isChinese: isChinese),
            selector: #selector(tapQr)
        )
        qrBtn.frame = NSRect(x: xCursor, y: 5, width: 26, height: 28)
        actionBar.addSubview(qrBtn)
        xCursor += 28

        let privBtn = RightClickIconButton()
        privBtn.bezelStyle = .rounded
        privBtn.isBordered = false
        privBtn.wantsLayer = true
        privBtn.layer?.cornerRadius = 6
        privBtn.target = self
        privBtn.action = #selector(tapPrivacyRedact)
        privBtn.toolTip = L10n.Capture.actionPrivacy.resolve(isChinese: isChinese)
        privBtn.image = NSImage(systemSymbolName: PinClipIcons.redact, accessibilityDescription: privBtn.toolTip)
        privBtn.imagePosition = .imageOnly
        privBtn.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        privBtn.title = ""
        privBtn.onRightClick = { [weak self] event in
            self?.showPrivacyOptionsMenu(from: event)
        }
        privacyButton = privBtn
        privacyButton.frame = NSRect(x: xCursor, y: 5, width: 26, height: 28)
        actionBar.addSubview(privacyButton)
        xCursor += 30

        let recordBtn = makeIconButton(
            symbol: PinClipIcons.screenRecording,
            tooltip: L10n.Capture.actionRecord.resolve(isChinese: isChinese),
            tint: NSColor.systemRed.withAlphaComponent(0.92),
            selector: #selector(tapRecord)
        )
        recordBtn.frame = NSRect(x: xCursor, y: 5, width: 26, height: 28)
        actionBar.addSubview(recordBtn)
        xCursor += 30

        let scrollBtn = makeIconButton(
            symbol: PinClipIcons.scrollCapture,
            tooltip: L10n.Capture.actionScroll.resolve(isChinese: isChinese),
            tint: DesignTokens.Theme.Capture.success.dark,
            selector: #selector(tapScroll)
        )
        scrollBtn.frame = NSRect(x: xCursor, y: 5, width: 26, height: 28)
        actionBar.addSubview(scrollBtn)
        xCursor += 30

        // 3. Output actions: Pin, OCR Copy, Translate, Save, Copy, Cancel
        let outputSpecs: [(icon: String, title: String, tip: L10nText, primary: Bool, selector: Selector)] = [
            (PinClipIcons.pin, L10n.Capture.actionPin.resolve(isChinese: isChinese), L10n.Capture.actionPin, false, #selector(tapPin)),
            (PinClipIcons.ocrTranslate, "OCR", L10n.Capture.actionOcr, false, #selector(tapOcr)),
            (PinClipIcons.translate, L10n.Capture.actionTranslate.resolve(isChinese: isChinese), L10n.Capture.actionTranslate, false, #selector(tapTranslate)),
            (PinClipIcons.save, L10n.Capture.actionSave.resolve(isChinese: isChinese), L10n.Capture.actionSave, false, #selector(tapSave)),
            (PinClipIcons.copy, L10n.Capture.actionCopy.resolve(isChinese: isChinese), L10n.Capture.actionCopy, true, #selector(tapCopy))
        ]

        for spec in outputSpecs {
            let btn = HudPillButton(
                symbol: spec.icon,
                title: spec.title,
                tooltip: spec.tip.resolve(isChinese: isChinese),
                isPrimaryAccent: spec.primary,
                target: self,
                action: spec.selector
            )
            btn.frame = NSRect(x: xCursor, y: 5, width: btn.idealWidth, height: 28)
            if spec.selector == #selector(tapOcr) {
                btn.onRightClick = { [weak self, weak btn] event in
                    guard let self, let btn else { return }
                    self.showOcrTableMenu(from: event, anchor: btn)
                }
            }
            actionBar.addSubview(btn)
            xCursor += btn.idealWidth + 4
        }

        // Cancel button
        let cancelBtn = makeIconButton(
            symbol: "xmark",
            tooltip: L10n.Capture.actionCancel.resolve(isChinese: isChinese),
            tint: NSColor.systemRed.withAlphaComponent(0.92),
            selector: #selector(tapCancel)
        )
        cancelBtn.frame = NSRect(x: xCursor, y: 5, width: 26, height: 28)
        actionBar.addSubview(cancelBtn)
        xCursor += 30

        actionBar.frame = NSRect(x: 0, y: 0, width: xCursor + 2, height: 38)
        toolIndicatorHost.frame = actionBar.bounds
        if let hostLayer = toolIndicatorHost.layer {
            toolIndicator.applyColors(isDark: true)
            toolIndicator.install(into: hostLayer)
        }
        addSubview(actionBar)
        refreshToolbarState()
    }

    private func setupStyleBar() {
        configureHudBar(styleBar, cornerRadius: 9)
        strokeIndicatorHost.wantsLayer = true
        strokeIndicatorHost.autoresizingMask = [.width, .height]
        styleBar.addSubview(strokeIndicatorHost)
        var xCursor: CGFloat = 8

        // Color swatches from unified DesignTokens.annotationPalette
        for (idx, color) in DesignTokens.annotationPalette.enumerated() {
            let btn = NSButton(frame: NSRect(x: xCursor, y: 6, width: 22, height: 22))
            btn.isBordered = false
            btn.title = ""
            btn.tag = idx
            btn.target = self
            btn.action = #selector(tapColorSwatch(_:))
            btn.wantsLayer = true
            btn.layer?.cornerRadius = 11
            btn.layer?.backgroundColor = color.cgColor
            styleBar.addSubview(btn)
            colorButtons.append(btn)
            xCursor += 26
        }

        // Divider
        xCursor += 3
        styleBar.addSubview(makeDivider(x: xCursor, y: 8, height: 18))
        xCursor += 8

        // Stroke width presets (S / M / L) from unified DesignTokens.strokePresets
        for (idx, preset) in DesignTokens.strokePresets.enumerated() {
            let btn = NSButton(frame: NSRect(x: xCursor, y: 5, width: 26, height: 24))
            btn.isBordered = false
            btn.tag = idx
            btn.target = self
            btn.action = #selector(tapStrokePreset(_:))
            btn.wantsLayer = true
            btn.layer?.cornerRadius = 6
            btn.attributedTitle = NSAttributedString(
                string: preset.label,
                attributes: [
                    .foregroundColor: NSColor.white.withAlphaComponent(0.92),
                    .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
                ]
            )
            styleBar.addSubview(btn)
            strokeButtons.append(btn)
            xCursor += 29
        }

        styleBar.frame = NSRect(x: 0, y: 0, width: xCursor + 5, height: 34)
        strokeIndicatorHost.frame = styleBar.bounds
        if let hostLayer = strokeIndicatorHost.layer {
            strokeIndicator.applyColors(isDark: true)
            strokeIndicator.install(into: hostLayer)
        }
        addSubview(styleBar)
        refreshStyleBarState()
    }

    private func refreshToolbarState() {
        for (tool, btn) in toolButtons {
            let isSelected = (tool == activeTool)
            btn.layer?.backgroundColor = NSColor.clear.cgColor
            btn.contentTintColor = isSelected ? .white : NSColor.white.withAlphaComponent(0.9)
        }

        if let tool = activeTool, let activeBtn = toolButtons[tool] {
            toolIndicator.setFrame(activeBtn.frame, animated: !actionBar.isHidden)
        } else {
            toolIndicator.setVisible(false, animated: !actionBar.isHidden)
        }

        let canUndo = !committedAnnotations.isEmpty
        let canRedo = !redoAnnotations.isEmpty
        // Keep undo/redo clickable so empty taps trigger shake feedback
        undoButton.isEnabled = true
        undoButton.alphaValue = canUndo ? 1.0 : 0.34
        redoButton.isEnabled = true
        redoButton.alphaValue = canRedo ? 1.0 : 0.34

        if let beautifyButton {
            beautifyButton.contentTintColor = isBeautifyEnabled
                ? DesignTokens.Aurora.end.dynamic
                : NSColor.white.withAlphaComponent(0.9)
            beautifyButton.layer?.backgroundColor = isBeautifyEnabled
                ? DesignTokens.Aurora.mid.cgColor(isDark: true).copy(alpha: 0.32)
                : NSColor.clear.cgColor
        }

        if let privacyButton {
            let active = hasActivePrivacyMasks && !hidesPrivacyMasksInPreview
            privacyButton.contentTintColor = active
                ? DesignTokens.Aurora.end.dynamic
                : NSColor.white.withAlphaComponent(0.9)
            privacyButton.layer?.backgroundColor = active
                ? DesignTokens.Aurora.mid.cgColor(isDark: true).copy(alpha: 0.32)
                : NSColor.clear.cgColor
        }

        refreshStyleBarState()
    }

    private func refreshStyleBarState() {
        let disableColor = (activeTool == .mosaic || activeTool == .spotlight)
        for (idx, btn) in colorButtons.enumerated() {
            let selected = (idx == activeColorIndex) && !disableColor
            btn.isEnabled = !disableColor
            btn.alphaValue = disableColor ? 0.25 : 1.0
            btn.layer?.borderWidth = selected ? 2.4 : 0.75
            btn.layer?.borderColor = selected
                ? NSColor.white.cgColor
                : NSColor.white.withAlphaComponent(0.35).cgColor
            if let layer = btn.layer {
                let scale: CGFloat = selected ? 1.15 : 1.0
                let cx = layer.bounds.midX
                let cy = layer.bounds.midY
                var t = CATransform3DIdentity
                t = CATransform3DTranslate(t, cx, cy, 0)
                t = CATransform3DScale(t, scale, scale, 1)
                t = CATransform3DTranslate(t, -cx, -cy, 0)
                layer.transform = t
            }
        }

        for (idx, btn) in strokeButtons.enumerated() {
            let selected = (idx == activeStrokeIndex)
            btn.layer?.backgroundColor = selected
                ? NSColor.clear.cgColor
                : NSColor.white.withAlphaComponent(0.08).cgColor
        }
        if activeStrokeIndex >= 0, activeStrokeIndex < strokeButtons.count {
            strokeIndicator.setFrame(strokeButtons[activeStrokeIndex].frame, animated: !styleBar.isHidden)
        }
    }

    private func animateToolbarPopIn(_ bar: NSView) {
        guard PinMotion.allowsFade, let layer = bar.layer else { return }
        layer.removeAnimation(forKey: "hud.pop")
        layer.removeAnimation(forKey: "hud.fade")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.0
        fade.toValue = 1.0
        fade.duration = DesignTokens.Motion.Duration.fast
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.opacity = 1.0
        layer.add(fade, forKey: "hud.fade")

        if PinMotion.allowsTransform {
            let cx = layer.bounds.midX
            let cy = layer.bounds.midY
            var from = CATransform3DIdentity
            from = CATransform3DTranslate(from, cx, cy, 0)
            from = CATransform3DScale(from, 0.92, 0.92, 1)
            from = CATransform3DTranslate(from, -cx, -cy + 6, 0)
            layer.transform = CATransform3DIdentity
            let spring = PinMotion.springAnimation(
                DesignTokens.Motion.Spring.bouncy,
                keyPath: "transform",
                from: NSValue(caTransform3D: from),
                to: NSValue(caTransform3D: CATransform3DIdentity)
            )
            layer.add(spring, forKey: "hud.pop")
        }
    }

    private func playSelectionBreathingConfirmation() {
        guard PinMotion.allowsTransform else { return }
        let pulse = CAKeyframeAnimation(keyPath: "lineWidth")
        pulse.values = [1.75, 3.6, 1.75]
        pulse.keyTimes = [0.0, 0.38, 1.0]
        pulse.duration = DesignTokens.Motion.Duration.normal
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        selectionBorderLayer.add(pulse, forKey: "selection.breath")
    }

    private func updateToolbarsVisibility() {
        guard case .selected(let rect) = phase else {
            actionBar.isHidden = true
            styleBar.isHidden = true
            wasActionBarVisible = false
            wasStyleBarVisible = false
            return
        }

        let becomingVisibleAction = !wasActionBarVisible
        actionBar.isHidden = false
        wasActionBarVisible = true

        let showStyle = (activeTool != nil)
        let becomingVisibleStyle = showStyle && !wasStyleBarVisible
        styleBar.isHidden = !showStyle
        wasStyleBarVisible = showStyle

        let barW = actionBar.frame.width
        let barH = actionBar.frame.height
        let styleW = styleBar.frame.width
        let styleH = styleBar.frame.height
        let margin: CGFloat = 8
        let gap: CGFloat = 6
        let combinedH = showStyle ? (barH + gap + styleH) : barH

        var barX = rect.maxX - barW
        barX = min(max(margin, barX), bounds.width - barW - margin)

        let barY: CGFloat
        let styleY: CGFloat
        if rect.maxY + margin + combinedH <= bounds.height - margin {
            // Standard: action bar below selection, style pill right beneath action bar
            barY = rect.maxY + margin
            styleY = barY + barH + gap
        } else if rect.minY - margin - combinedH >= margin {
            // Above selection: style pill above action bar so action bar stays closest to selection
            barY = rect.minY - margin - barH
            styleY = barY - gap - styleH
        } else {
            // Selection spans near-fullscreen: tuck neatly inside bottom-right
            barY = rect.maxY - margin - barH
            styleY = barY - gap - styleH
        }

        actionBar.frame = NSRect(x: round(barX), y: round(barY), width: barW, height: barH)
        if becomingVisibleAction {
            animateToolbarPopIn(actionBar)
        }
        if showStyle {
            let styleX = min(max(margin, barX), bounds.width - styleW - margin)
            styleBar.frame = NSRect(x: round(styleX), y: round(styleY), width: styleW, height: styleH)
            if becomingVisibleStyle {
                animateToolbarPopIn(styleBar)
            }
        }
    }

    private func isPointInToolbars(_ pt: CGPoint) -> Bool {
        if !actionBar.isHidden && actionBar.frame.contains(pt) { return true }
        if !styleBar.isHidden && styleBar.frame.contains(pt) { return true }
        return false
    }

    // MARK: - Zero-Backing-Store Layered Rendering (120fps)

    private func refreshOverlayLayers() {
        let cutoutRect: CGRect?
        let highlightLabel: String?
        switch phase {
        case .hovering:
            cutoutRect = isRulerMode ? nil : hoveredCandidate?.rect
            highlightLabel = isRulerMode ? nil : hoveredCandidate?.displayLabel
        case .draggingNew(let anchor, let current):
            cutoutRect = normalizedRect(anchor, current)
            highlightLabel = nil
        case .selected(let rect):
            cutoutRect = rect
            highlightLabel = nil
        case .movingSelection(let rect, _):
            cutoutRect = rect
            highlightLabel = nil
        case .resizingSelection(let rect, _, _):
            cutoutRect = rect
            highlightLabel = nil
        case .drawingAnnotation(let rect, _, _, _):
            cutoutRect = rect
            highlightLabel = nil
        }

        let validCutout: CGRect? = {
            guard let r = cutoutRect, r.width >= 2, r.height >= 2 else { return nil }
            return r
        }()

        // 1. Update vector dim mask, border, and resize handles without implicit CA animations
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if isRulerMode {
            dimLayer.path = nil
        } else {
            let dimPath = CGMutablePath()
            dimPath.addRect(bounds)
            if let rect = validCutout {
                dimPath.addRect(rect)
            }
            dimLayer.path = dimPath
        }

        if let rect = validCutout {
            selectionBorderLayer.path = CGPath(rect: rect.insetBy(dx: -1, dy: -1), transform: nil)
            if case .selected = phase {
                let handlesPath = CGMutablePath()
                for handle in ResizeHandle.allCases {
                    let pt = handlePoint(for: handle, in: rect)
                    handlesPath.addEllipse(in: CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8))
                }
                handlesLayer.path = handlesPath
            } else {
                handlesLayer.path = nil
            }
        } else {
            selectionBorderLayer.path = nil
            handlesLayer.path = nil
        }

        if let selIndex = selectedAnnotationIndex,
           selIndex < committedAnnotations.count,
           editingTextAnnotationIndex != selIndex,
           validCutout != nil {
            let selBounds = annotationBounds(for: committedAnnotations[selIndex])
            let outline = CGMutablePath()
            outline.addRect(selBounds.insetBy(dx: -4, dy: -4))
            annotationOutlineLayer.path = outline
            let dots = CGMutablePath()
            for handle in ResizeHandle.allCases {
                let hp = handlePoint(for: handle, in: selBounds)
                dots.addRect(CGRect(x: hp.x - 3.5, y: hp.y - 3.5, width: 7, height: 7))
            }
            annotationHandleLayer.path = dots
        } else {
            annotationOutlineLayer.path = nil
            annotationHandleLayer.path = nil
        }

        if isRulerMode, let start = rulerStartPt, let end = rulerEndPt, hypot(end.x - start.x, end.y - start.y) >= 1 {
            let linePath = CGMutablePath()
            linePath.move(to: start)
            linePath.addLine(to: end)
            let dx = end.x - start.x
            let dy = end.y - start.y
            let len = hypot(dx, dy)
            let nx = -dy / len * 6.0
            let ny = dx / len * 6.0
            linePath.move(to: CGPoint(x: start.x - nx, y: start.y - ny))
            linePath.addLine(to: CGPoint(x: start.x + nx, y: start.y + ny))
            linePath.move(to: CGPoint(x: end.x - nx, y: end.y - ny))
            linePath.addLine(to: CGPoint(x: end.x + nx, y: end.y + ny))
            rulerLineLayer.path = linePath

            if abs(dx) >= 2 && abs(dy) >= 2 {
                let guidePath = CGMutablePath()
                let corner = CGPoint(x: end.x, y: start.y)
                guidePath.move(to: start)
                guidePath.addLine(to: corner)
                guidePath.addLine(to: end)
                rulerGuideLayer.path = guidePath
            } else {
                rulerGuideLayer.path = nil
            }
        } else {
            rulerLineLayer.path = nil
            rulerGuideLayer.path = nil
        }

        CATransaction.commit()

        // 2. Annotation subview: only allocated & sized to cutoutRect when annotations exist
        let sourceAnnotations: [AnnotationItem]
        if let editIdx = editingTextAnnotationIndex, committedAnnotations.indices.contains(editIdx) {
            sourceAnnotations = committedAnnotations.enumerated().compactMap { $0.offset == editIdx ? nil : $0.element }
        } else {
            sourceAnnotations = committedAnnotations
        }
        let previewAnnotations = Self.visibleAnnotations(
            sourceAnnotations, hidingPrivacyMasks: hidesPrivacyMasksInPreview
        )
        if let rect = validCutout, (!previewAnnotations.isEmpty || activePreviewAnnotation != nil) {
            annotationView.isHidden = false
            annotationView.frame = rect
            annotationView.update(
                committed: previewAnnotations,
                preview: activePreviewAnnotation,
                mosaicImage: cachedMosaicImage,
                overlayBounds: bounds,
                cutoutOrigin: rect.origin
            )
        } else if !annotationView.isHidden {
            annotationView.isHidden = true
            annotationView.frame = .zero
            annotationView.clear()
        }

        // 3. Dimension & window name pill (or live pixel ruler readout)
        if isRulerMode, let start = rulerStartPt, let end = rulerEndPt, hypot(end.x - start.x, end.y - start.y) >= 1 {
            let readout = formatRulerReadout(from: start, to: end)
            let pillSize = badgeView.update(text: readout.display)
            let midX = (start.x + end.x) / 2
            let midY = min(start.y, end.y)
            let pillX = min(max(8, midX - pillSize.width / 2), bounds.width - pillSize.width - 8)
            let pillY = midY >= pillSize.height + 16 ? midY - pillSize.height - 10 : max(start.y, end.y) + 10
            badgeView.frame = CGRect(origin: CGPoint(x: round(pillX), y: round(min(pillY, bounds.height - pillSize.height - 8))), size: pillSize)
            badgeView.isHidden = false
        } else if let rect = validCutout {
            let pxW = Int(round(rect.width * snapshot.backingScale))
            let pxH = Int(round(rect.height * snapshot.backingScale))
            let badgeText: String
            if let label = highlightLabel, !label.isEmpty {
                let short = label.count > 28 ? String(label.prefix(27)) + "…" : label
                badgeText = "\(short)  ·  \(pxW) × \(pxH)"
            } else {
                badgeText = "\(pxW) × \(pxH)"
            }
            let pillSize = badgeView.update(text: badgeText)
            let pillX = min(max(6, rect.minX), bounds.width - pillSize.width - 6)
            let pillY = rect.minY >= pillSize.height + 10 ? rect.minY - pillSize.height - 6 : rect.minY + 6
            badgeView.frame = CGRect(origin: CGPoint(x: round(pillX), y: round(pillY)), size: pillSize)
            badgeView.isHidden = false
        } else {
            badgeView.isHidden = true
        }

        // 4. Magnifier loupe (only ~132x141 pt backing store)
        switch phase {
        case .hovering, .draggingNew, .resizingSelection:
            updateMagnifierLoupe(at: cursorPt)
            loupeView.isHidden = false
        default:
            loupeView.isHidden = true
        }

        // 5. Top-center hint banner during initial hover
        if case .hovering = phase {
            let sz = hintBannerView.preferredSize
            hintBannerView.frame = CGRect(
                x: round((bounds.width - sz.width) / 2),
                y: 18,
                width: sz.width,
                height: sz.height
            )
            hintBannerView.isHidden = false
        } else {
            hintBannerView.isHidden = true
        }
    }

    private func updateMagnifierLoupe(at pt: CGPoint) {
        let loupeW: CGFloat = 158
        let totalH: CGFloat = 152
        let offset: CGFloat = 20

        var x = pt.x + offset
        var y = pt.y + offset
        if x + loupeW > bounds.width - 10 { x = pt.x - loupeW - offset }
        if y + totalH > bounds.height - 10 { y = pt.y - totalH - offset }
        loupeView.frame = CGRect(x: round(x), y: round(y), width: loupeW, height: totalH)

        let scaleX = CGFloat(snapshot.image.width) / max(bounds.width, 1)
        let scaleY = CGFloat(snapshot.image.height) / max(bounds.height, 1)
        let pxX = Int(floor(pt.x * scaleX))
        let pxY = Int(floor(pt.y * scaleY))

        let cropRect = CGRect(
            x: max(0, min(snapshot.image.width - 11, pxX - 5)),
            y: max(0, min(snapshot.image.height - 9, pxY - 4)),
            width: 11,
            height: 9
        )
        let zoomed = snapshot.image.cropping(to: cropRect)
        let sampled = samplePixelColor(pxX: pxX, pxY: pxY)
        loupeView.update(
            zoomed: zoomed,
            color: sampled.nsColor,
            colorLabel: sampled.formatted,
            pxX: pxX,
            pxY: pxY,
            hint: L10n.Capture.loupeHint.resolve(isChinese: isChinese)
        )
    }

    // MARK: - Pointer & Keyboard Interaction

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        cursorPt = pt

        switch phase {
        case .hovering:
            hoveredCandidate = hitWindowCandidate(at: pt)
            NSCursor.crosshair.set()
            refreshOverlayLayers()

        case .selected(let rect):
            if isPointInToolbars(pt) {
                NSCursor.arrow.set()
            } else if hitAnnotationHandle(at: pt) != nil {
                NSCursor.crosshair.set()
            } else if hitResizeHandle(at: pt, in: rect) != nil {
                NSCursor.crosshair.set()
            } else if rect.contains(pt) {
                if isPointInsideSelectedAnnotation(pt) {
                    NSCursor.openHand.set()
                } else if let tool = activeTool {
                    if tool == .text {
                        NSCursor.iBeam.set()
                    } else {
                        NSCursor.crosshair.set()
                    }
                } else {
                    NSCursor.openHand.set()
                }
            } else {
                NSCursor.arrow.set()
            }

        default:
            break
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        cursorPt = pt

        if isPointInToolbars(pt) {
            return
        }

        switch phase {
        case .hovering:
            if isRulerMode {
                rulerStartPt = pt
                rulerEndPt = pt
                isDraggingRuler = true
                refreshOverlayLayers()
                return
            }
            pendingClickDownPt = pt
            pendingClickCandidate = hoveredCandidate

        case .selected(let rect):
            if inlineTextField != nil {
                commitInlineTextIfNeeded()
                // If user clicked outside the rect just to finish typing, don't start another action
                if !rect.contains(pt) { return }
            }

            // Selected annotation handles take priority, even when an annotation tool is active
            if let handle = hitAnnotationHandle(at: pt) {
                beginAnnotationDrag(mode: .resizing(handle), at: pt)
                return
            }

            // Always allow resizing via the 8 selection handles even when an annotation tool is active
            if let handle = hitResizeHandle(at: pt, in: rect) {
                phase = .resizingSelection(initialRect: rect, handle: handle, startPt: pt)
                updateToolbarsVisibility()
                refreshOverlayLayers()
                return
            }

            if rect.contains(pt) {
                // Double-clicking an existing text annotation opens it for in-place re-editing
                if event.clickCount == 2, let textIdx = hitTextAnnotationIndex(at: pt) {
                    beginEditingTextAnnotation(at: textIdx, in: rect)
                    return
                }

                // Dragging inside the currently selected annotation always moves it first
                if isPointInsideSelectedAnnotation(pt) {
                    beginAnnotationDrag(mode: .moving, at: pt)
                    return
                }

                if activeTool == .text {
                    beginInlineTextInput(at: pt, in: rect)
                    return
                }
                if activeTool == .step {
                    let nextNum = committedAnnotations.reduce(0) { acc, item in
                        if case .step(_, let number, _, _) = item { return max(acc, number) }
                        return acc
                    } + 1
                    let diameter = max(24, activeStrokeWidth * 7.2)
                    commitAnnotation(.step(pt, nextNum, activeColor, diameter))
                    return
                }

                if let tool = activeTool {
                    if tool == .mosaic {
                        ensureMosaicImage()
                    }
                    phase = .drawingAnnotation(rect: rect, tool: tool, startPt: pt, points: [pt])
                    activePreviewAnnotation = nil
                    return
                }

                // No active tool: clicking any existing annotation selects and starts moving it
                if let index = hitAnnotationIndex(at: pt) {
                    selectedAnnotationIndex = index
                    beginAnnotationDrag(mode: .moving, at: pt)
                    return
                }

                // Empty interior: double-click copies immediately, drag moves selection
                if event.clickCount == 2 {
                    tapCopy()
                    return
                }
                NSCursor.closedHand.set()
                phase = .movingSelection(initialRect: rect, startPt: pt)
                updateToolbarsVisibility()
                refreshOverlayLayers()
                return
            }

            // Clicking outside starts a fresh selection only when not actively annotating
            if activeTool == nil && committedAnnotations.isEmpty {
                pendingClickDownPt = pt
                pendingClickCandidate = hitWindowCandidate(at: pt)
                phase = .hovering
                updateToolbarsVisibility()
                refreshOverlayLayers()
            }

        default:
            break
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = clampedPoint(convert(event.locationInWindow, from: nil))
        cursorPt = pt

        switch phase {
        case .hovering:
            if isRulerMode && isDraggingRuler, let start = rulerStartPt {
                let target = event.modifierFlags.contains(.shift)
                    ? Self.snappedLineEnd(from: start, to: pt, in: bounds)
                    : pt
                rulerEndPt = target
                refreshOverlayLayers()
                return
            }
            if let start = pendingClickDownPt, hypot(pt.x - start.x, pt.y - start.y) >= 4 {
                phase = .draggingNew(anchor: start, current: pt)
                pendingClickDownPt = nil
                pendingClickCandidate = nil
                refreshOverlayLayers()
            }

        case .draggingNew(let anchor, _):
            phase = .draggingNew(anchor: anchor, current: pt)
            refreshOverlayLayers()

        case .movingSelection(let initialRect, let startPt):
            let dx = pt.x - startPt.x
            let dy = pt.y - startPt.y
            let nextX = min(max(0, initialRect.origin.x + dx), bounds.width - initialRect.width)
            let nextY = min(max(0, initialRect.origin.y + dy), bounds.height - initialRect.height)
            let moved = CGRect(x: nextX, y: nextY, width: initialRect.width, height: initialRect.height)
            phase = .movingSelection(initialRect: moved, startPt: pt)
            refreshOverlayLayers()

        case .resizingSelection(let initialRect, let handle, let startPt):
            let resized = applyResize(rect: initialRect, handle: handle, delta: CGPoint(x: pt.x - startPt.x, y: pt.y - startPt.y))
            phase = .resizingSelection(initialRect: resized, handle: handle, startPt: pt)
            refreshOverlayLayers()

        case .drawingAnnotation(let rect, let tool, let startPt, var points):
            let clamped = CGPoint(
                x: min(max(rect.minX, pt.x), rect.maxX),
                y: min(max(rect.minY, pt.y), rect.maxY)
            )
            let stroke = activeStrokeWidth
            let shiftHeld = event.modifierFlags.contains(.shift)

            switch tool {
            case .rect:
                let r = normalizedRect(startPt, clamped)
                activePreviewAnnotation = .rect(r, activeColor, stroke)

            case .ellipse:
                let r = Self.constrainedEllipseRect(from: startPt, to: clamped, in: rect, circle: shiftHeld)
                activePreviewAnnotation = .ellipse(r, activeColor, stroke)

            case .line:
                let endPt = shiftHeld ? Self.snappedLineEnd(from: startPt, to: clamped, in: rect) : clamped
                activePreviewAnnotation = .line(startPt, endPt, activeColor, stroke)

            case .arrow:
                activePreviewAnnotation = .arrow(startPt, clamped, activeColor, stroke)

            case .pen:
                if let last = points.last, hypot(clamped.x - last.x, clamped.y - last.y) >= 1.5 {
                    points.append(clamped)
                }
                phase = .drawingAnnotation(rect: rect, tool: tool, startPt: startPt, points: points)
                activePreviewAnnotation = .pen(points, activeColor, stroke)

            case .highlighter:
                if let last = points.last, hypot(clamped.x - last.x, clamped.y - last.y) >= 1.5 {
                    points.append(clamped)
                }
                phase = .drawingAnnotation(rect: rect, tool: tool, startPt: startPt, points: points)
                activePreviewAnnotation = .highlighter(points, activeColor, stroke * 3.8)

            case .mosaic:
                if let last = points.last, hypot(clamped.x - last.x, clamped.y - last.y) >= 2.0 {
                    points.append(clamped)
                }
                phase = .drawingAnnotation(rect: rect, tool: tool, startPt: startPt, points: points)
                activePreviewAnnotation = .mosaic(points, stroke * 3.8)

            case .spotlight:
                let r = normalizedRect(startPt, clamped)
                activePreviewAnnotation = .spotlight(r)

            case .text, .step:
                break
            }
            refreshOverlayLayers()

        case .selected(let rect):
            updateAnnotationDrag(at: pt, in: rect)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = clampedPoint(convert(event.locationInWindow, from: nil))
        cursorPt = pt

        switch phase {
        case .hovering:
            if isRulerMode {
                isDraggingRuler = false
                refreshOverlayLayers()
                return
            }
            if let candidate = pendingClickCandidate ?? hitWindowCandidate(at: pt) {
                finalizeSelection(candidate.rect)
            }
            pendingClickDownPt = nil
            pendingClickCandidate = nil

        case .draggingNew(let anchor, let current):
            let rect = normalizedRect(anchor, current)
            if rect.width >= 6 && rect.height >= 6 {
                finalizeSelection(rect)
            } else {
                phase = .hovering
                refreshOverlayLayers()
            }

        case .movingSelection(let rect, _):
            NSCursor.openHand.set()
            if cachedPrivacyRect != rect { clearPrivacyCache() }
            phase = .selected(rect)
            updateToolbarsVisibility()
            refreshOverlayLayers()

        case .resizingSelection(let rect, _, _):
            if cachedPrivacyRect != rect { clearPrivacyCache() }
            phase = .selected(rect)
            updateToolbarsVisibility()
            refreshOverlayLayers()

        case .drawingAnnotation(let rect, _, _, _):
            if let item = activePreviewAnnotation {
                commitAnnotation(item)
            }
            activePreviewAnnotation = nil
            phase = .selected(rect)
            refreshOverlayLayers()

        case .selected:
            annotationDrag = nil
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if inlineTextField != nil {
            cancelInlineTextInput()
            return
        }

        switch phase {
        case .selected:
            if selectedAnnotationIndex != nil {
                selectedAnnotationIndex = nil
                annotationDrag = nil
                refreshOverlayLayers()
                return
            }
            if activeTool != nil {
                // Right-click exits active annotation tool back to selection mode
                setActiveTool(nil)
            } else {
                // Next right-click resets selection back to hover
                committedAnnotations.removeAll()
                redoAnnotations.removeAll()
                hidesPrivacyMasksInPreview = false
                selectedAnnotationIndex = nil
                annotationDrag = nil
                clearPrivacyCache()
                activePreviewAnnotation = nil
                refreshToolbarState()
                phase = .hovering
                hoveredCandidate = hitWindowCandidate(at: cursorPt)
                updateToolbarsVisibility()
                refreshOverlayLayers()
            }
        default:
            if isRulerMode {
                toggleRulerMode(false)
            } else {
                cancelWithAnimation()
            }
        }
    }

    override func flagsChanged(with event: NSEvent) {
        let shiftDown = event.modifierFlags.contains(.shift)
        if shiftDown && !wasShiftPressed {
            switch phase {
            case .hovering where isRulerMode && isDraggingRuler:
                break
            case .hovering, .draggingNew, .resizingSelection:
                colorSampleFormat = colorSampleFormat.next()
                updateMagnifierLoupe(at: cursorPt)
            default:
                break
            }
        }
        wasShiftPressed = shiftDown
        super.flagsChanged(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard !isFinishing else { return }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        switch Int(event.keyCode) {
        case kVK_Escape:
            if inlineTextField != nil {
                cancelInlineTextInput()
            } else if isRulerMode {
                toggleRulerMode(false)
            } else if selectedAnnotationIndex != nil {
                selectedAnnotationIndex = nil
                annotationDrag = nil
                refreshOverlayLayers()
            } else if activeTool != nil {
                setActiveTool(nil)
                refreshOverlayLayers()
            } else {
                cancelWithAnimation()
            }

        case kVK_Delete, kVK_ForwardDelete:
            if selectedAnnotationIndex != nil {
                deleteSelectedAnnotation()
            } else {
                super.keyDown(with: event)
            }

        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            if selectedAnnotationIndex != nil {
                let step: CGFloat = mods.contains(.shift) ? 10 : 1
                let keyCode = Int(event.keyCode)
                let dx = keyCode == kVK_LeftArrow ? -step : (keyCode == kVK_RightArrow ? step : 0)
                let dy = keyCode == kVK_UpArrow ? -step : (keyCode == kVK_DownArrow ? step : 0)
                nudgeSelectedAnnotation(dx: dx, dy: dy)
            } else {
                super.keyDown(with: event)
            }

        // Undo / Redo
        case kVK_ANSI_Z where mods == .command:
            undoAnnotation()

        case kVK_ANSI_Z where mods == [.command, .shift]:
            redoAnnotation()

        // Inline tool hotkeys (1-0) & Hovering capture utilities (D ruler, Space repeat, 3/5 delay)
        case kVK_ANSI_D where mods.isEmpty:
            if case .hovering = phase { toggleRulerMode(!isRulerMode) }
        case kVK_Space where mods.isEmpty:
            if case .hovering = phase, !isRulerMode, let last = lastRegion {
                finalizeSelection(last)
            }
        case kVK_ANSI_1 where mods.isEmpty:
            if case .selected = phase { toggleAnnotationTool(.rect) }
        case kVK_ANSI_2 where mods.isEmpty:
            if case .selected = phase { toggleAnnotationTool(.arrow) }
        case kVK_ANSI_3 where mods.isEmpty:
            if case .selected = phase {
                toggleAnnotationTool(.pen)
            } else if case .hovering = phase, !isRulerMode {
                onAction(.delayCapture(3))
            }
        case kVK_ANSI_4 where mods.isEmpty:
            if case .selected = phase { toggleAnnotationTool(.mosaic) }
        case kVK_ANSI_5 where mods.isEmpty:
            if case .selected = phase {
                toggleAnnotationTool(.text)
            } else if case .hovering = phase, !isRulerMode {
                onAction(.delayCapture(5))
            }
        case kVK_ANSI_6 where mods.isEmpty:
            if case .selected = phase { toggleAnnotationTool(.step) }
        case kVK_ANSI_7 where mods.isEmpty:
            if case .selected = phase { toggleAnnotationTool(.spotlight) }
        case kVK_ANSI_8 where mods.isEmpty:
            if case .selected = phase { toggleAnnotationTool(.ellipse) }
        case kVK_ANSI_9 where mods.isEmpty:
            if case .selected = phase { toggleAnnotationTool(.line) }
        case kVK_ANSI_0 where mods.isEmpty:
            if case .selected = phase { toggleAnnotationTool(.highlighter) }

        // Color picker / Ruler measurement copy in hovering, Copy in selected
        case kVK_ANSI_C where mods.isEmpty:
            if case .hovering = phase {
                if isRulerMode, let start = rulerStartPt, let end = rulerEndPt, hypot(end.x - start.x, end.y - start.y) >= 1 {
                    let readout = formatRulerReadout(from: start, to: end)
                    onAction(.copyMeasurement(readout.copyValue))
                } else {
                    let scaleX = CGFloat(snapshot.image.width) / max(bounds.width, 1)
                    let scaleY = CGFloat(snapshot.image.height) / max(bounds.height, 1)
                    let sampled = samplePixelColor(
                        pxX: Int(floor(cursorPt.x * scaleX)),
                        pxY: Int(floor(cursorPt.y * scaleY))
                    )
                    onAction(.copyColor(sampled.formatted))
                }
            } else if case .selected = phase {
                tapCopy()
            }

        case kVK_ANSI_C where mods.contains(.command):
            tapCopy()

        case kVK_Return:
            tapCopy()

        case kVK_ANSI_P where mods.isEmpty:
            if case .selected = phase { emitSelectedAction { .pin($0) } }

        case kVK_ANSI_O where mods.isEmpty:
            if case .selected = phase { emitSelectedAction { .ocr($0) } }

        case kVK_ANSI_Q where mods.isEmpty:
            if case .selected = phase { emitSelectedAction { .qr($0) } }

        case kVK_ANSI_M where mods.isEmpty:
            if case .selected = phase { performPrivacyRedaction() }

        case kVK_ANSI_R where mods.isEmpty:
            if case .selected(let rect) = phase {
                triggerRecord(rect: rect)
            }

        case kVK_ANSI_L where mods.isEmpty:
            if case .selected(let rect) = phase {
                triggerScroll(rect: rect)
            }

        case kVK_ANSI_B where mods == .shift:
            if case .selected = phase { cycleBeautifyPreset() }

        case kVK_ANSI_B where mods.isEmpty:
            if case .selected = phase { tapBeautify() }

        case kVK_ANSI_T where mods.isEmpty:
            if case .selected = phase { emitSelectedAction { .translate($0) } }

        case kVK_ANSI_S where mods.contains(.command):
            if case .selected = phase { emitSelectedAction { .save($0) } }

        default:
            super.keyDown(with: event)
        }
    }

    private func toggleRulerMode(_ enabled: Bool) {
        isRulerMode = enabled
        isDraggingRuler = false
        rulerStartPt = nil
        rulerEndPt = nil
        pendingClickDownPt = nil
        pendingClickCandidate = nil
        refreshHintBannerText()
        refreshOverlayLayers()
    }

    private func refreshHintBannerText() {
        if isRulerMode {
            hintBannerView.configure(text: L10n.Capture.rulerHint.resolve(isChinese: isChinese))
            return
        }
        var parts = [L10n.Capture.hintSelect.resolve(isChinese: isChinese)]
        if lastRegion != nil {
            parts.append(L10n.Capture.hintRepeatSuffix.resolve(isChinese: isChinese))
        }
        parts.append(L10n.Capture.hintToolsSuffix.resolve(isChinese: isChinese))
        hintBannerView.configure(text: parts.joined(separator: " · "))
    }

    private func formatRulerReadout(from start: CGPoint, to end: CGPoint) -> (display: String, copyValue: String) {
        let scaleX = CGFloat(snapshot.image.width) / max(bounds.width, 1)
        let scaleY = CGFloat(snapshot.image.height) / max(bounds.height, 1)
        let dxPx = Int(round(abs(end.x - start.x) * scaleX))
        let dyPx = Int(round(abs(end.y - start.y) * scaleY))
        let lenPx = Int(round(hypot(abs(end.x - start.x) * scaleX, abs(end.y - start.y) * scaleY)))
        let lenPt = Int(round(hypot(end.x - start.x, end.y - start.y)))
        let isRetina = snapshot.backingScale > 1.01

        if dxPx == 0 || dyPx == 0 {
            let primary = "\(lenPx) px"
            let display = isRetina ? "\(primary)  ·  \(lenPt) pt" : primary
            return (display, primary)
        }
        let deg = Int(round(abs(atan2(end.y - start.y, end.x - start.x)) * 180.0 / .pi))
        let display = "\(dxPx) × \(dyPx) px  ·  L \(lenPx) px (\(deg)°)"
        let copy = "\(dxPx) × \(dyPx) px (\(lenPx) px)"
        return (display, copy)
    }

    private func finalizeSelection(_ rect: CGRect) {
        if autoTranslateMode {
            let payload = ScreenshotCapturePayload(rect: rect, annotations: [], mosaicImage: nil, beautify: false, beautifyPreset: beautifyPreset)
            confirmWithFlash(rect: rect) { [weak self] in
                self?.onAction(.translate(payload))
            }
            return
        }
        if cachedPrivacyRect != rect {
            clearPrivacyCache()
        }
        selectedAnnotationIndex = nil
        annotationDrag = nil
        phase = .selected(rect)
        updateToolbarsVisibility()
        refreshOverlayLayers()
        playSelectionBreathingConfirmation()
    }

    // MARK: - Inline Annotation State & Text Input

    private func ensureMosaicImage() {
        if cachedMosaicImage == nil {
            cachedMosaicImage = AnnotationRenderer.makeMosaicImage(from: snapshot.image)
        }
    }

    private func toggleAnnotationTool(_ tool: AnnotationTool) {
        commitInlineTextIfNeeded()
        if activeTool == tool {
            setActiveTool(nil)
        } else {
            selectedAnnotationIndex = nil
            annotationDrag = nil
            setActiveTool(tool)
        }
        refreshOverlayLayers()
    }

    private func setActiveTool(_ tool: AnnotationTool?) {
        activeTool = tool
        if tool == .mosaic {
            ensureMosaicImage()
        }
        refreshToolbarState()
        updateToolbarsVisibility()
    }

    private func commitAnnotation(_ item: AnnotationItem) {
        committedAnnotations.append(item)
        redoAnnotations.removeAll()
        selectedAnnotationIndex = committedAnnotations.count - 1
        annotationDrag = nil
        refreshToolbarState()
        refreshOverlayLayers()
    }

    private func undoAnnotation() {
        commitInlineTextIfNeeded()
        guard let last = committedAnnotations.popLast() else {
            PinMotion.shake(layer: undoButton.layer, amplitude: 4)
            return
        }
        redoAnnotations.append(last)
        selectedAnnotationIndex = nil
        annotationDrag = nil
        refreshToolbarState()
        refreshOverlayLayers()
    }

    private func redoAnnotation() {
        commitInlineTextIfNeeded()
        guard let next = redoAnnotations.popLast() else {
            PinMotion.shake(layer: redoButton.layer, amplitude: 4)
            return
        }
        committedAnnotations.append(next)
        selectedAnnotationIndex = nil
        annotationDrag = nil
        refreshToolbarState()
        refreshOverlayLayers()
    }

    private func beginInlineTextInput(
        at pt: CGPoint,
        in rect: CGRect,
        initialText: String = "",
        color: NSColor? = nil,
        fontSize: CGFloat? = nil,
        editingIndex: Int? = nil
    ) {
        cancelInlineTextInput()

        let resolvedFontSize = fontSize ?? max(14, activeStrokeWidth * 3.4)
        let resolvedColor = color ?? activeColor
        let fieldH = resolvedFontSize + 12
        let maxW = max(110, rect.maxX - pt.x - 8)
        let width = min(280, maxW)
        let originX = editingIndex != nil
            ? min(max(rect.minX + 2, pt.x - 3), max(rect.minX + 2, rect.maxX - width - 2))
            : min(pt.x, max(rect.minX + 4, rect.maxX - width - 4))
        let originY = editingIndex != nil
            ? min(max(rect.minY + 2, pt.y - 3), max(rect.minY + 2, rect.maxY - fieldH - 2))
            : min(max(rect.minY + 4, pt.y - resolvedFontSize * 0.5), max(rect.minY + 4, rect.maxY - fieldH - 4))

        let field = NSTextField(frame: NSRect(x: originX, y: originY, width: width, height: fieldH))
        field.font = NSFont.systemFont(ofSize: resolvedFontSize, weight: .semibold)
        field.textColor = resolvedColor
        field.backgroundColor = NSColor.black.withAlphaComponent(0.62)
        field.drawsBackground = true
        field.isBordered = false
        field.isBezeled = false
        field.focusRingType = .none
        field.wantsLayer = true
        field.layer?.cornerRadius = 5
        field.layer?.borderWidth = 1.25
        field.layer?.borderColor = resolvedColor.cgColor
        field.placeholderString = L10n.Capture.textPlaceholder.resolve(isChinese: isChinese)
        field.stringValue = initialText
        field.delegate = self

        addSubview(field)
        inlineTextField = field
        inlineTextOrigin = editingIndex != nil ? pt : CGPoint(x: originX + 3, y: originY + 3)
        editingTextAnnotationIndex = editingIndex
        editingTextColor = resolvedColor
        editingTextFontSize = resolvedFontSize
        window?.makeFirstResponder(field)
        if !initialText.isEmpty {
            field.currentEditor()?.selectAll(nil)
        }
        if editingIndex != nil {
            refreshOverlayLayers()
        }
    }

    private func beginEditingTextAnnotation(at index: Int, in rect: CGRect) {
        guard committedAnnotations.indices.contains(index),
              case .text(let origin, let existing, let color, let fontSize) = committedAnnotations[index] else {
            return
        }
        selectedAnnotationIndex = index
        annotationDrag = nil
        beginInlineTextInput(
            at: origin,
            in: rect,
            initialText: existing,
            color: color,
            fontSize: fontSize,
            editingIndex: index
        )
    }

    private func hitTextAnnotationIndex(at pt: CGPoint) -> Int? {
        guard !committedAnnotations.isEmpty else { return nil }
        for index in stride(from: committedAnnotations.count - 1, through: 0, by: -1) {
            let item = committedAnnotations[index]
            guard case .text = item else { continue }
            if annotationBounds(for: item).insetBy(dx: -4, dy: -4).contains(pt) {
                return index
            }
        }
        return nil
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitInlineTextIfNeeded()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelInlineTextInput()
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !isCancellingInlineText else { return }
        commitInlineTextIfNeeded()
    }

    private func commitInlineTextIfNeeded() {
        guard let field = inlineTextField, let origin = inlineTextOrigin else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let editIdx = editingTextAnnotationIndex
        let color = editingTextColor ?? activeColor
        let fontSize = editingTextFontSize ?? max(14, activeStrokeWidth * 3.4)

        isCancellingInlineText = true
        field.delegate = nil
        field.removeFromSuperview()
        inlineTextField = nil
        inlineTextOrigin = nil
        editingTextAnnotationIndex = nil
        editingTextColor = nil
        editingTextFontSize = nil
        isCancellingInlineText = false
        window?.makeFirstResponder(self)

        if let editIdx, committedAnnotations.indices.contains(editIdx) {
            if text.isEmpty {
                committedAnnotations.remove(at: editIdx)
                selectedAnnotationIndex = nil
            } else {
                committedAnnotations[editIdx] = .text(origin, text, color, fontSize)
                selectedAnnotationIndex = editIdx
            }
            redoAnnotations.removeAll()
            annotationDrag = nil
            refreshToolbarState()
            refreshOverlayLayers()
        } else if !text.isEmpty {
            commitAnnotation(.text(origin, text, color, fontSize))
        }
    }

    private func cancelInlineTextInput() {
        guard let field = inlineTextField else { return }
        let wasEditing = editingTextAnnotationIndex != nil
        isCancellingInlineText = true
        field.delegate = nil
        field.removeFromSuperview()
        inlineTextField = nil
        inlineTextOrigin = nil
        editingTextAnnotationIndex = nil
        editingTextColor = nil
        editingTextFontSize = nil
        isCancellingInlineText = false
        window?.makeFirstResponder(self)
        if wasEditing {
            refreshOverlayLayers()
        }
    }

    private func emitSelectedAction(
        includeHiddenPrivacyMasks: Bool = true,
        _ builder: (ScreenshotCapturePayload) -> ScreenshotOverlayAction
    ) {
        guard !isFinishing else { return }
        commitInlineTextIfNeeded()
        guard case .selected(let rect) = phase else { return }
        let annotations = Self.visibleAnnotations(
            committedAnnotations,
            hidingPrivacyMasks: !includeHiddenPrivacyMasks && hidesPrivacyMasksInPreview
        )
        let payload = ScreenshotCapturePayload(
            rect: rect,
            annotations: annotations,
            mosaicImage: cachedMosaicImage,
            beautify: isBeautifyEnabled,
            beautifyPreset: beautifyPreset
        )
        let action = builder(payload)
        confirmWithFlash(rect: rect) { [weak self] in
            self?.onAction(action)
        }
    }

    /// 60ms white confirmation flash inside the selection rect, guarded against duplicate exports.
    private func confirmWithFlash(rect: CGRect, completion: @escaping () -> Void) {
        guard !isFinishing, !isPrivacyScanning else { return }
        isFinishing = true
        PinMotion.haptic(.generic)

        guard PinMotion.allowsFade else {
            completion()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        flashLayer.frame = rect
        flashLayer.isHidden = false
        flashLayer.opacity = 0
        CATransaction.commit()

        let anim = CAKeyframeAnimation(keyPath: "opacity")
        anim.values = [0.62, 0.0]
        anim.duration = 0.065
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        flashLayer.add(anim, forKey: "capture.flash")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.065) {
            completion()
        }
    }

    /// Fast fade-out of dim scrim & chrome before cancelling overlay.
    private func cancelWithAnimation() {
        guard !isFinishing else { return }
        isFinishing = true
        guard PinMotion.allowsFade else {
            onAction(.cancel)
            return
        }
        let duration = DesignTokens.Motion.Duration.fast
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = PinMotion.exitTimingFunction
            chromeHostView.animator().alphaValue = 0
            badgeView.animator().alphaValue = 0
            hintBannerView.animator().alphaValue = 0
            loupeView.animator().alphaValue = 0
            actionBar.animator().alphaValue = 0
            styleBar.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.onAction(.cancel)
        })
    }

    // MARK: - Action & Style Bar Handlers

    @objc private func tapAnnotationTool(_ sender: NSButton) {
        let tools: [AnnotationTool] = [.rect, .arrow, .pen, .mosaic, .text, .step, .spotlight, .ellipse, .line, .highlighter]
        guard sender.tag >= 0, sender.tag < tools.count else { return }
        toggleAnnotationTool(tools[sender.tag])
    }

    @objc private func tapColorSwatch(_ sender: NSButton) {
        activeColorIndex = sender.tag
        refreshStyleBarState()
        PinMotion.pop(layer: sender.layer, peakScale: 1.26)
        if let field = inlineTextField {
            editingTextColor = activeColor
            field.textColor = activeColor
            field.layer?.borderColor = activeColor.cgColor
        }
    }

    @objc private func tapStrokePreset(_ sender: NSButton) {
        activeStrokeIndex = sender.tag
        refreshStyleBarState()
    }

    @objc private func tapUndo() { undoAnnotation() }
    @objc private func tapRedo() { redoAnnotation() }
    @objc private func tapPin() { emitSelectedAction { .pin($0) } }
    @objc private func tapOcr() { emitSelectedAction { .ocr($0) } }

    private func showOcrTableMenu(from event: NSEvent, anchor: NSView) {
        let menu = NSMenu()
        let tsv = NSMenuItem(
            title: L10n.Pin.copyTableTsv.resolve(isChinese: isChinese),
            action: #selector(tapOcrTableTsv),
            keyEquivalent: ""
        )
        tsv.target = self
        menu.addItem(tsv)

        let md = NSMenuItem(
            title: L10n.Pin.copyTableMd.resolve(isChinese: isChinese),
            action: #selector(tapOcrTableMd),
            keyEquivalent: ""
        )
        md.target = self
        menu.addItem(md)
        NSMenu.popUpContextMenu(menu, with: event, for: anchor)
    }

    @objc private func tapOcrTableTsv() {
        emitSelectedAction { .ocrTable($0, .tsv) }
    }

    @objc private func tapOcrTableMd() {
        emitSelectedAction { .ocrTable($0, .markdown) }
    }
    @objc private func tapQr() { emitSelectedAction { .qr($0) } }
    @objc private func tapPrivacyRedact() { performPrivacyRedaction() }
    @objc private func tapRecord() {
        if case .selected(let rect) = phase {
            triggerRecord(rect: rect)
        }
    }

    private func triggerRecord(rect: CGRect) {
        guard !isFinishing, rect.width >= 16, rect.height >= 16 else { return }
        commitInlineTextIfNeeded()
        isFinishing = true
        onAction(.record(rect))
    }
    @objc private func tapScroll() {
        if case .selected(let rect) = phase {
            triggerScroll(rect: rect)
        }
    }
    static func blocksScrollCapture(scanning: Bool, annotations: [AnnotationItem]) -> Bool {
        scanning || annotations.contains { item in
            switch item {
            case .mosaic, .redaction: return true
            default: return false
            }
        }
    }

    private func triggerScroll(rect: CGRect) {
        guard !isFinishing, rect.width >= 48, rect.height >= 48 else { return }
        if Self.blocksScrollCapture(scanning: isPrivacyScanning, annotations: committedAnnotations) {
            showPrivacyToast(L10n.Scroll.privacyBlocked.resolve(isChinese: isChinese))
            return
        }
        commitInlineTextIfNeeded()
        isFinishing = true
        onAction(.scroll(rect))
    }
    @objc private func tapBeautify() {
        isBeautifyEnabled.toggle()
        PinMotion.haptic(.alignment)
        refreshToolbarState()
        let label = beautifyPreset.label.resolve(isChinese: isChinese)
        let msg = isBeautifyEnabled
            ? "\(L10n.Capture.beautifyOn.resolve(isChinese: isChinese)) · \(label)"
            : L10n.Capture.beautifyOff.resolve(isChinese: isChinese)
        showPrivacyToast(msg)
    }

    private func cycleBeautifyPreset() {
        beautifyPreset = beautifyPreset.next()
        BeautifyPreset.lastSelected = beautifyPreset
        isBeautifyEnabled = true
        PinMotion.haptic(.alignment)
        refreshToolbarState()
        let label = beautifyPreset.label.resolve(isChinese: isChinese)
        showPrivacyToast("\(L10n.Capture.beautifyOn.resolve(isChinese: isChinese)) · \(label)")
    }

    private func showBeautifyPresetMenu(from event: NSEvent) {
        let menu = NSMenu()
        for (idx, preset) in BeautifyPreset.allCases.enumerated() {
            let item = NSMenuItem(
                title: preset.label.resolve(isChinese: isChinese),
                action: #selector(selectBeautifyPreset(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = idx
            item.state = (isBeautifyEnabled && beautifyPreset == preset) ? .on : .off
            menu.addItem(item)
        }
        NSMenu.popUpContextMenu(menu, with: event, for: beautifyButton)
    }

    @objc private func selectBeautifyPreset(_ sender: NSMenuItem) {
        let all = BeautifyPreset.allCases
        guard sender.tag >= 0, sender.tag < all.count else { return }
        beautifyPreset = all[sender.tag]
        BeautifyPreset.lastSelected = beautifyPreset
        isBeautifyEnabled = true
        PinMotion.haptic(.alignment)
        refreshToolbarState()
        let label = beautifyPreset.label.resolve(isChinese: isChinese)
        showPrivacyToast("\(L10n.Capture.beautifyOn.resolve(isChinese: isChinese)) · \(label)")
    }
    @objc private func tapTranslate() { emitSelectedAction { .translate($0) } }
    @objc private func tapSave() { emitSelectedAction { .save($0) } }
    @objc private func tapCopy() {
        emitSelectedAction(includeHiddenPrivacyMasks: false) { .copy($0) }
    }
    @objc private func tapCancel() { cancelWithAnimation() }

    // Standard macOS Edit menu responder targets (routed by NSApp.mainMenu for ⌘Z / ⇧⌘Z / ⌘C)
    @objc func undo(_ sender: Any?) { undoAnnotation() }
    @objc func redo(_ sender: Any?) { redoAnnotation() }
    @objc func copy(_ sender: Any?) { tapCopy() }

    // MARK: - Geometry & Color Helpers

    private func hitWindowCandidate(at pt: CGPoint) -> WindowSnapCandidate? {
        snapshot.windows.first(where: { $0.rect.contains(pt) })
    }

    private func clampedPoint(_ pt: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(0, pt.x), bounds.width),
            y: min(max(0, pt.y), bounds.height)
        )
    }

    private func normalizedRect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }

    private func handlePoint(for handle: ResizeHandle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .top: return CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func hitResizeHandle(at pt: CGPoint, in rect: CGRect) -> ResizeHandle? {
        for handle in ResizeHandle.allCases {
            let hp = handlePoint(for: handle, in: rect)
            if hypot(pt.x - hp.x, pt.y - hp.y) <= 8 {
                return handle
            }
        }
        return nil
    }

    private func applyResize(rect: CGRect, handle: ResizeHandle, delta: CGPoint) -> CGRect {
        var minX = rect.minX
        var maxX = rect.maxX
        var minY = rect.minY
        var maxY = rect.maxY

        switch handle {
        case .topLeft: minX += delta.x; minY += delta.y
        case .top: minY += delta.y
        case .topRight: maxX += delta.x; minY += delta.y
        case .right: maxX += delta.x
        case .bottomRight: maxX += delta.x; maxY += delta.y
        case .bottom: maxY += delta.y
        case .bottomLeft: minX += delta.x; maxY += delta.y
        case .left: minX += delta.x
        }

        if maxX - minX < 16 {
            if handle == .left || handle == .topLeft || handle == .bottomLeft { minX = maxX - 16 } else { maxX = minX + 16 }
        }
        if maxY - minY < 16 {
            if handle == .top || handle == .topLeft || handle == .topRight { minY = maxY - 16 } else { maxY = minY + 16 }
        }

        minX = max(0, minX)
        minY = max(0, minY)
        maxX = min(bounds.width, maxX)
        maxY = min(bounds.height, maxY)
        return CGRect(x: minX, y: minY, width: max(16, maxX - minX), height: max(16, maxY - minY))
    }

    // MARK: - Privacy Redaction (Local OCR + Sensitive Pattern Detection + Instant Toggle)

    private var hasActivePrivacyMasks: Bool {
        committedAnnotations.contains(where: Self.isPrivacyMask)
    }

    private func clearPrivacyCache() {
        if let id = privacySelectionID { client.endPrivacySelection(id) }
        privacySelectionID = nil
        cachedPrivacyRect = nil
        if isPrivacyScanning {
            finishPrivacyScan()
            privacyToastView.isHidden = true
        }
    }

    private func finishPrivacyScan() {
        isPrivacyScanning = false
        privacyButton?.isEnabled = true
    }

    private nonisolated static func isPrivacyMask(_ annotation: AnnotationItem) -> Bool {
        if case .redaction = annotation { return true }
        return false
    }

    nonisolated static func visibleAnnotations(
        _ annotations: [AnnotationItem], hidingPrivacyMasks: Bool
    ) -> [AnnotationItem] {
        guard hidingPrivacyMasks else { return annotations }
        return annotations.filter { !isPrivacyMask($0) }
    }

    private func isAnnotationVisibleInPreview(_ annotation: AnnotationItem) -> Bool {
        !(hidesPrivacyMasksInPreview && Self.isPrivacyMask(annotation))
    }

    private func togglePrivacyPreview() {
        hidesPrivacyMasksInPreview.toggle()
        if let index = selectedAnnotationIndex, committedAnnotations.indices.contains(index),
           !isAnnotationVisibleInPreview(committedAnnotations[index]) {
            selectedAnnotationIndex = nil
            annotationDrag = nil
        }
        PinMotion.haptic(.alignment)
        refreshToolbarState()
        refreshOverlayLayers()
        if hidesPrivacyMasksInPreview {
            showPrivacyToast(L10n.Capture.privacyHidden.resolve(isChinese: isChinese))
        } else {
            let count = committedAnnotations.reduce(0) { count, item in
                if case .redaction = item { return count + 1 }
                return count
            }
            let text = L10n.Capture.privacyDonePrefix.resolve(isChinese: isChinese)
                + "\(count)" + L10n.Capture.privacyDoneSuffix.resolve(isChinese: isChinese)
            showPrivacyToast(text)
        }
    }

    private func showPrivacyOptionsMenu(from event: NSEvent) {
        guard !isPrivacyScanning, !isFinishing, inlineTextField == nil else { return }
        guard case .selected = phase else { return }

        let includeAvatarsDefault = (try? client.getAppSettings().resolvedPrivacyRedactAvatars) ?? true
        let menu = NSMenu()

        let allItem = NSMenuItem(
            title: L10n.Capture.privacyMenuAll.resolve(isChinese: isChinese),
            action: #selector(tapPrivacyMenuAll),
            keyEquivalent: ""
        )
        allItem.target = self
        menu.addItem(allItem)

        let textOnlyItem = NSMenuItem(
            title: L10n.Capture.privacyMenuTextOnly.resolve(isChinese: isChinese),
            action: #selector(tapPrivacyMenuTextOnly),
            keyEquivalent: ""
        )
        textOnlyItem.target = self
        menu.addItem(textOnlyItem)

        let avatarsOnlyItem = NSMenuItem(
            title: L10n.Capture.privacyMenuAvatarsOnly.resolve(isChinese: isChinese),
            action: #selector(tapPrivacyMenuAvatarsOnly),
            keyEquivalent: ""
        )
        avatarsOnlyItem.target = self
        menu.addItem(avatarsOnlyItem)

        menu.addItem(.separator())

        let toggleDefaultItem = NSMenuItem(
            title: L10n.Capture.privacyMenuIncludeAvatars.resolve(isChinese: isChinese),
            action: #selector(tapPrivacyMenuToggleDefaultAvatars),
            keyEquivalent: ""
        )
        toggleDefaultItem.target = self
        toggleDefaultItem.state = includeAvatarsDefault ? .on : .off
        menu.addItem(toggleDefaultItem)

        let styleItem = NSMenuItem(
            title: L10n.Capture.privacyMenuSolid.resolve(isChinese: isChinese),
            action: #selector(toggleSolidPrivacyMasks),
            keyEquivalent: ""
        )
        styleItem.target = self
        styleItem.state = solidPrivacyMasks ? .on : .off
        menu.addItem(styleItem)

        NSMenu.popUpContextMenu(menu, with: event, for: privacyButton)
    }

    @objc private func tapPrivacyMenuAll() {
        performPrivacyRedaction(includeText: true, includeAvatars: true, replaceMasks: true)
    }

    @objc private func tapPrivacyMenuTextOnly() {
        performPrivacyRedaction(includeText: true, includeAvatars: false, replaceMasks: true)
    }

    @objc private func tapPrivacyMenuAvatarsOnly() {
        performPrivacyRedaction(includeText: false, includeAvatars: true, replaceMasks: true)
    }

    @objc private func tapPrivacyMenuToggleDefaultAvatars() {
        let current = (try? client.getAppSettings().resolvedPrivacyRedactAvatars) ?? true
        let next = !current
        guard (try? client.setPrivacyRedactAvatars(next)) != nil else {
            showPrivacyToast(L10n.Capture.privacyFailed.resolve(isChinese: isChinese))
            return
        }
        if hasActivePrivacyMasks {
            performPrivacyRedaction(includeText: true, includeAvatars: next, replaceMasks: true)
        }
    }

    @objc private func toggleSolidPrivacyMasks() {
        let solid = !solidPrivacyMasks
        if !solid && (hasActivePrivacyMasks || redoAnnotations.contains(where: {
            if case .redaction = $0 { return true }
            return false
        })) {
            ensureMosaicImage()
            guard cachedMosaicImage != nil else { return }
        }
        solidPrivacyMasks = solid
        func restyle(_ item: AnnotationItem) -> AnnotationItem {
            if case .redaction(let rect, _) = item { return .redaction(rect, solid: solid) }
            return item
        }
        committedAnnotations = committedAnnotations.map(restyle)
        redoAnnotations = redoAnnotations.map(restyle)
        refreshOverlayLayers()
    }

    private func performPrivacyRedaction(
        includeText: Bool = true,
        includeAvatars: Bool? = nil,
        replaceMasks: Bool = false
    ) {
        guard !isPrivacyScanning, !isFinishing, inlineTextField == nil else { return }
        guard case .selected(let rect) = phase, rect.width >= 4, rect.height >= 4 else { return }

        if cachedPrivacyRect != rect { clearPrivacyCache() }
        if !replaceMasks && hasActivePrivacyMasks {
            togglePrivacyPreview()
            return
        }

        #if DEBUG
        let started = DispatchTime.now()
        #endif
        let selectionID: UInt64
        if let id = privacySelectionID {
            selectionID = id
        } else {
            guard let id = try? client.beginPrivacySelection() else {
                showPrivacyToast(L10n.Capture.privacyFailed.resolve(isChinese: isChinese))
                return
            }
            privacySelectionID = id
            cachedPrivacyRect = rect
            selectionID = id
        }

        isPrivacyScanning = true
        privacyButton?.isEnabled = false
        showPrivacyToast(L10n.Capture.privacyScanning.resolve(isChinese: isChinese), autoHide: false)

        let client = self.client
        let image = snapshot.image
        let viewSize = bounds.size
        let avatars = includeAvatars ?? (try? client.getAppSettings().resolvedPrivacyRedactAvatars) ?? true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            #if DEBUG
            let workerStarted = DispatchTime.now()
            var cacheRequestMS: UInt64 = 0
            var pixelPreparationMS: UInt64? = nil
            var scanMS: UInt64? = nil
            #endif
            let result = autoreleasepool { () -> PrivacyScanResult? in
                let cached = try? client.scanPrivacySelection(
                    selectionID, includeText: includeText, includeAvatars: avatars
                )
                #if DEBUG
                cacheRequestMS = Self.privacyElapsedMS(since: workerStarted)
                #endif
                guard let cached else { return nil }
                guard cached.needs_pixels else { return cached }

                #if DEBUG
                let pixelsStarted = DispatchTime.now()
                #endif
                let pixels = ScreenFreezeCapture.privacyPixels(from: image, localRect: rect, viewSize: viewSize)
                #if DEBUG
                pixelPreparationMS = Self.privacyElapsedMS(since: pixelsStarted)
                #endif
                guard let pixels else { return nil }

                #if DEBUG
                let scanStarted = DispatchTime.now()
                #endif
                let scan = try? client.scanPrivacySelection(
                    selectionID, includeText: includeText, includeAvatars: avatars, pixels: pixels
                )
                #if DEBUG
                scanMS = Self.privacyElapsedMS(since: scanStarted)
                #endif
                return scan
            }
            #if DEBUG
            let workerTiming = (cacheRequestMS, pixelPreparationMS, scanMS)
            let queueMS = (workerStarted.uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
            #endif
            DispatchQueue.main.async {
                guard let self, self.privacySelectionID == selectionID else { return }
                defer { self.finishPrivacyScan() }
                guard !self.isFinishing else { return }
                guard case .selected(let currentRect) = self.phase,
                      currentRect == rect, self.annotationDrag == nil else {
                    self.privacyToastView.isHidden = true
                    return
                }
                guard let result, !result.needs_pixels else {
                    self.showPrivacyToast(L10n.Capture.privacyFailed.resolve(isChinese: self.isChinese))
                    return
                }
                #if DEBUG
                let applyStarted = DispatchTime.now()
                #endif
                self.applyPrivacyScan(result, in: rect, replace: replaceMasks)
                #if DEBUG
                let (requestMS, pixelsMS, scanMS) = workerTiming
                let pixels = pixelsMS.map { String($0) } ?? "-"
                let scan = scanMS.map { String($0) } ?? "-"
                let applyMS = Self.privacyElapsedMS(since: applyStarted)
                let totalMS = Self.privacyElapsedMS(since: started)
                print("[privacy-ui] selection=\(selectionID) setup_and_queue_ms=\(queueMS) "
                    + "cache_request_ms=\(requestMS) pixels_ms=\(pixels) scan_ms=\(scan) apply_ms=\(applyMS) total_ms=\(totalMS)")
                #endif
            }
        }
    }

    #if DEBUG
    private nonisolated static func privacyElapsedMS(since start: DispatchTime) -> UInt64 {
        (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }
    #endif

    private func applyPrivacyScan(_ result: PrivacyScanResult, in rect: CGRect, replace: Bool) {
        let masked = applyPrivacyRegions(
            result.regions,
            in: rect,
            replacingExisting: replace && !result.hasFailure && result.faces != .unavailable
        )
        let warning: L10nText?
        if result.ocr == .failed && result.faces != .completed && result.regions.isEmpty {
            warning = L10n.Capture.privacyFailed
        } else if result.hasFailure {
            warning = L10n.Capture.privacyPartial
        } else if result.faces == .unavailable {
            warning = L10n.Capture.privacyFacesUnavailable
        } else if result.ner == .unavailable {
            warning = L10n.Capture.privacyNerUnavailable
        } else {
            warning = nil
        }
        if masked > 0 {
            let done = L10n.Capture.privacyDonePrefix.resolve(isChinese: isChinese)
                + "\(masked)" + L10n.Capture.privacyDoneSuffix.resolve(isChinese: isChinese)
            showPrivacyToast(warning.map { done + " · " + $0.resolve(isChinese: isChinese) } ?? done)
        } else if let warning {
            showPrivacyToast(warning.resolve(isChinese: isChinese))
        } else {
            showPrivacyToast(L10n.Capture.privacyNone.resolve(isChinese: isChinese))
        }
    }

    private func applyPrivacyRegions(
        _ regions: [PrivacyRegion],
        in rect: CGRect,
        replacingExisting: Bool = false
    ) -> Int {
        var newItems: [AnnotationItem] = []
        for region in regions {
            let raw = CGRect(
                x: rect.minX + CGFloat(region.x) * rect.width,
                y: rect.minY + CGFloat(region.y) * rect.height,
                width: max(2, CGFloat(region.width) * rect.width),
                height: max(2, CGFloat(region.height) * rect.height)
            )
            let maskRect = raw.intersection(rect)
            guard !maskRect.isNull, maskRect.width >= 2, maskRect.height >= 2 else { continue }
            if !replacingExisting && isRegionAlreadyRedacted(maskRect) { continue }
            newItems.append(.redaction(maskRect, solid: solidPrivacyMasks))
        }
        guard !newItems.isEmpty else { return 0 }
        if !solidPrivacyMasks {
            ensureMosaicImage()
            guard cachedMosaicImage != nil else { return 0 }
        }
        if replacingExisting {
            committedAnnotations.removeAll {
                if case .redaction = $0 { return true }
                return false
            }
        }
        committedAnnotations.append(contentsOf: newItems)
        hidesPrivacyMasksInPreview = false
        redoAnnotations.removeAll()
        selectedAnnotationIndex = nil
        annotationDrag = nil
        refreshToolbarState()
        refreshOverlayLayers()
        return newItems.count
    }

    private func isRegionAlreadyRedacted(_ region: CGRect) -> Bool {
        committedAnnotations.contains { item in
            guard case .redaction(let existing, _) = item else { return false }
            return existing.standardized.contains(region)
        }
    }

    private func showPrivacyToast(_ text: String, autoHide: Bool = true) {
        privacyToastHideWork?.cancel()
        privacyToastHideWork = nil
        privacyToastView.configure(text: text)
        let size = privacyToastView.preferredSize
        privacyToastView.frame = CGRect(
            x: round((bounds.width - size.width) / 2),
            y: 20,
            width: size.width,
            height: size.height
        )
        privacyToastView.isHidden = false
        guard autoHide else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.privacyToastView.isHidden = true
        }
        privacyToastHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    // MARK: - Annotation Editing (Select / Move / Resize)

    private func hitAnnotationIndex(at pt: CGPoint) -> Int? {
        guard !committedAnnotations.isEmpty else { return nil }
        for index in stride(from: committedAnnotations.count - 1, through: 0, by: -1) {
            let annotation = committedAnnotations[index]
            if isAnnotationVisibleInPreview(annotation), annotationBounds(for: annotation).contains(pt) {
                return index
            }
        }
        return nil
    }

    private func hitAnnotationHandle(at pt: CGPoint) -> ResizeHandle? {
        guard let index = selectedAnnotationIndex, index < committedAnnotations.count else { return nil }
        let rect = annotationBounds(for: committedAnnotations[index])
        for handle in ResizeHandle.allCases {
            let hp = handlePoint(for: handle, in: rect)
            if hypot(pt.x - hp.x, pt.y - hp.y) <= 8 {
                return handle
            }
        }
        return nil
    }

    private func isPointInsideSelectedAnnotation(_ pt: CGPoint) -> Bool {
        guard let index = selectedAnnotationIndex, index < committedAnnotations.count else { return false }
        return annotationBounds(for: committedAnnotations[index]).contains(pt)
    }

    private func beginAnnotationDrag(mode: AnnotationDragMode, at pt: CGPoint) {
        guard let index = selectedAnnotationIndex, index < committedAnnotations.count else { return }
        let item = committedAnnotations[index]
        let bounds = annotationBounds(for: item)
        annotationDrag = AnnotationDragState(index: index, initial: item, initialBounds: bounds, startPt: pt, mode: mode)
        refreshOverlayLayers()
    }

    private func updateAnnotationDrag(at pt: CGPoint, in selectionRect: CGRect) {
        guard let drag = annotationDrag, drag.index < committedAnnotations.count else { return }
        let dx = pt.x - drag.startPt.x
        let dy = pt.y - drag.startPt.y
        let target: CGRect
        switch drag.mode {
        case .moving:
            let moved = drag.initialBounds.offsetBy(dx: dx, dy: dy)
            target = clampRectInside(moved, in: selectionRect)
        case .resizing(let handle):
            target = applyAnnotationResize(
                initial: drag.initialBounds,
                handle: handle,
                delta: CGPoint(x: dx, y: dy),
                limit: selectionRect
            )
        }
        committedAnnotations[drag.index] = transformedAnnotation(drag.initial, from: drag.initialBounds, to: target, limit: selectionRect)
        refreshOverlayLayers()
    }

    private func clampRectInside(_ rect: CGRect, in limit: CGRect) -> CGRect {
        let w = min(rect.width, limit.width)
        let h = min(rect.height, limit.height)
        let x = min(max(rect.minX, limit.minX), max(limit.minX, limit.maxX - w))
        let y = min(max(rect.minY, limit.minY), max(limit.minY, limit.maxY - h))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private func applyAnnotationResize(initial: CGRect, handle: ResizeHandle, delta: CGPoint, limit: CGRect) -> CGRect {
        var minX = initial.minX
        var maxX = initial.maxX
        var minY = initial.minY
        var maxY = initial.maxY

        switch handle {
        case .topLeft: minX += delta.x; minY += delta.y
        case .top: minY += delta.y
        case .topRight: maxX += delta.x; minY += delta.y
        case .right: maxX += delta.x
        case .bottomRight: maxX += delta.x; maxY += delta.y
        case .bottom: maxY += delta.y
        case .bottomLeft: minX += delta.x; maxY += delta.y
        case .left: minX += delta.x
        }

        var left = min(max(min(minX, maxX), limit.minX), limit.maxX)
        var right = min(max(max(minX, maxX), limit.minX), limit.maxX)
        var top = min(max(min(minY, maxY), limit.minY), limit.maxY)
        var bottom = min(max(max(minY, maxY), limit.minY), limit.maxY)
        let minSize = min(16, min(limit.width, limit.height))

        if right - left < minSize {
            if handle == .left || handle == .topLeft || handle == .bottomLeft {
                left = max(limit.minX, right - minSize)
            } else {
                right = min(limit.maxX, left + minSize)
            }
        }
        if bottom - top < minSize {
            if handle == .top || handle == .topLeft || handle == .topRight {
                top = max(limit.minY, bottom - minSize)
            } else {
                bottom = min(limit.maxY, top + minSize)
            }
        }

        return CGRect(x: left, y: top, width: max(1, right - left), height: max(1, bottom - top))
    }

    private func annotationBounds(for item: AnnotationItem) -> CGRect {
        switch item {
        case .rect(let rect, _, let lineWidth):
            return rect.standardized.insetBy(dx: -lineWidth * 0.5, dy: -lineWidth * 0.5)
        case .ellipse(let rect, _, let lineWidth):
            return rect.standardized.insetBy(dx: -lineWidth * 0.5, dy: -lineWidth * 0.5)
        case .line(let start, let end, _, let lineWidth):
            let box = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            let pad = max(6, lineWidth * 1.5)
            return box.insetBy(dx: -pad, dy: -pad)
        case .arrow(let start, let end, _, let lineWidth):
            let box = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            let pad = max(8, lineWidth * 2.4)
            return box.insetBy(dx: -pad, dy: -pad)
        case .pen(let points, _, let lineWidth):
            return boundsOfPoints(points, padding: max(2, lineWidth * 0.5)) ?? .zero
        case .highlighter(let points, _, let lineWidth):
            return boundsOfPoints(points, padding: max(4, lineWidth * 0.5)) ?? .zero
        case .mosaic(let points, let brushWidth):
            return boundsOfPoints(points, padding: max(2, brushWidth * 0.5)) ?? .zero
        case .text(let origin, let string, _, let fontSize):
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold)
            ]
            let size = (string as NSString).size(withAttributes: attrs)
            return CGRect(x: origin.x, y: origin.y, width: max(1, size.width), height: max(1, size.height))
        case .step(let center, _, _, let diameter):
            let radius = max(10, diameter / 2)
            return CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        case .spotlight(let rect):
            return rect.standardized
        case .redaction(let rect, _):
            return rect.standardized
        }
    }

    private func boundsOfPoints(_ points: [CGPoint], padding: CGFloat) -> CGRect? {
        guard let first = points.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x)
            maxX = max(maxX, p.x)
            minY = min(minY, p.y)
            maxY = max(maxY, p.y)
        }
        return CGRect(
            x: minX - padding,
            y: minY - padding,
            width: max(2, maxX - minX + padding * 2),
            height: max(2, maxY - minY + padding * 2)
        )
    }

    private func mapPoint(_ point: CGPoint, from source: CGRect, to target: CGRect) -> CGPoint {
        let sx = target.width / max(0.001, source.width)
        let sy = target.height / max(0.001, source.height)
        return CGPoint(
            x: target.minX + (point.x - source.minX) * sx,
            y: target.minY + (point.y - source.minY) * sy
        )
    }

    private func mapRect(_ rect: CGRect, from source: CGRect, to target: CGRect) -> CGRect {
        let sx = target.width / max(0.001, source.width)
        let sy = target.height / max(0.001, source.height)
        let standardized = rect.standardized
        return CGRect(
            x: target.minX + (standardized.minX - source.minX) * sx,
            y: target.minY + (standardized.minY - source.minY) * sy,
            width: standardized.width * sx,
            height: standardized.height * sy
        )
    }

    private func resolveUniformScale(sx: CGFloat, sy: CGFloat) -> CGFloat {
        let xChanged = abs(sx - 1.0) > 1e-4
        let yChanged = abs(sy - 1.0) > 1e-4
        if xChanged && !yChanged { return sx }
        if yChanged && !xChanged { return sy }
        return min(sx, sy)
    }

    private func transformedAnnotation(_ item: AnnotationItem, from source: CGRect, to target: CGRect, limit: CGRect) -> AnnotationItem {
        let sx = target.width / max(0.001, source.width)
        let sy = target.height / max(0.001, source.height)
        let scale = resolveUniformScale(sx: sx, sy: sy)
        switch item {
        case .rect(let rect, let color, let lineWidth):
            return .rect(mapRect(rect, from: source, to: target), color, lineWidth)
        case .ellipse(let rect, let color, let lineWidth):
            return .ellipse(mapRect(rect, from: source, to: target), color, lineWidth)
        case .line(let start, let end, let color, let lineWidth):
            return .line(
                mapPoint(start, from: source, to: target),
                mapPoint(end, from: source, to: target),
                color,
                lineWidth
            )
        case .arrow(let start, let end, let color, let lineWidth):
            return .arrow(
                mapPoint(start, from: source, to: target),
                mapPoint(end, from: source, to: target),
                color,
                lineWidth
            )
        case .pen(let points, let color, let lineWidth):
            return .pen(points.map { mapPoint($0, from: source, to: target) }, color, lineWidth)
        case .highlighter(let points, let color, let lineWidth):
            return .highlighter(points.map { mapPoint($0, from: source, to: target) }, color, max(4, lineWidth * scale))
        case .mosaic(let points, let brushWidth):
            return .mosaic(points.map { mapPoint($0, from: source, to: target) }, max(4, brushWidth * scale))
        case .text(let origin, let string, let color, let fontSize):
            let newFontSize = min(max(fontSize * scale, 8), 160)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: newFontSize, weight: .semibold)
            ]
            let measured = (string as NSString).size(withAttributes: attrs)
            let mapped = mapPoint(origin, from: source, to: target)
            let clampedX = min(max(mapped.x, limit.minX), max(limit.minX, limit.maxX - measured.width))
            let clampedY = min(max(mapped.y, limit.minY), max(limit.minY, limit.maxY - measured.height))
            return .text(CGPoint(x: clampedX, y: clampedY), string, color, newFontSize)
        case .step(let center, let number, let color, let diameter):
            let maxDiameter = max(16, min(limit.width, limit.height))
            let newDiameter = min(max(diameter * scale, 16), maxDiameter)
            let r = newDiameter / 2
            let mapped = mapPoint(center, from: source, to: target)
            let clampedX = min(max(mapped.x, limit.minX + r), max(limit.minX + r, limit.maxX - r))
            let clampedY = min(max(mapped.y, limit.minY + r), max(limit.minY + r, limit.maxY - r))
            return .step(CGPoint(x: clampedX, y: clampedY), number, color, newDiameter)
        case .spotlight(let rect):
            return .spotlight(mapRect(rect, from: source, to: target))
        case .redaction(let rect, let solid):
            return .redaction(mapRect(rect, from: source, to: target), solid: solid)
        }
    }

    private static func constrainedEllipseRect(from start: CGPoint, to end: CGPoint, in limit: CGRect, circle: Bool) -> CGRect {
        var dx = end.x - start.x
        var dy = end.y - start.y
        if circle {
            let maxSideX = dx < 0 ? (start.x - limit.minX) : (limit.maxX - start.x)
            let maxSideY = dy < 0 ? (start.y - limit.minY) : (limit.maxY - start.y)
            let side = min(max(abs(dx), abs(dy)), max(0, min(maxSideX, maxSideY)))
            dx = dx < 0 ? -side : side
            dy = dy < 0 ? -side : side
        }
        let target = CGPoint(
            x: min(max(limit.minX, start.x + dx), limit.maxX),
            y: min(max(limit.minY, start.y + dy), limit.maxY)
        )
        return CGRect(
            x: min(start.x, target.x),
            y: min(start.y, target.y),
            width: abs(target.x - start.x),
            height: abs(target.y - start.y)
        )
    }

    private static func snappedLineEnd(from start: CGPoint, to end: CGPoint, in limit: CGRect) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = hypot(dx, dy)
        guard len > 1 else { return end }
        let angle = atan2(dy, dx)
        let snapped = (angle / (.pi / 4)).rounded() * (.pi / 4)
        return CGPoint(
            x: min(max(limit.minX, start.x + cos(snapped) * len), limit.maxX),
            y: min(max(limit.minY, start.y + sin(snapped) * len), limit.maxY)
        )
    }

    private func deleteSelectedAnnotation() {
        guard let index = selectedAnnotationIndex, index < committedAnnotations.count else { return }
        committedAnnotations.remove(at: index)
        selectedAnnotationIndex = nil
        annotationDrag = nil
        refreshToolbarState()
        refreshOverlayLayers()
    }

    private func nudgeSelectedAnnotation(dx: CGFloat, dy: CGFloat) {
        guard case .selected(let selectionRect) = phase,
              let index = selectedAnnotationIndex,
              index < committedAnnotations.count else { return }
        let item = committedAnnotations[index]
        let bounds = annotationBounds(for: item)
        let moved = bounds.offsetBy(dx: dx, dy: dy)
        let target = clampRectInside(moved, in: selectionRect)
        committedAnnotations[index] = transformedAnnotation(item, from: bounds, to: target, limit: selectionRect)
        refreshOverlayLayers()
    }

    private func samplePixelColor(pxX: Int, pxY: Int) -> (nsColor: NSColor, formatted: String) {
        let clampedX = min(max(0, pxX), snapshot.image.width - 1)
        let clampedY = min(max(0, pxY), snapshot.image.height - 1)
        let cropRect = CGRect(x: clampedX, y: clampedY, width: 1, height: 1)
        guard let onePx = snapshot.image.cropping(to: cropRect) else {
            return (.black, "#000000")
        }

        samplePixelBuf[0] = 0
        samplePixelBuf[1] = 0
        samplePixelBuf[2] = 0
        samplePixelBuf[3] = 255
        let ok = samplePixelBuf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: 1,
                      height: 1,
                      bitsPerComponent: 8,
                      bytesPerRow: 4,
                      space: sampleColorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.draw(onePx, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard ok else {
            return (.black, "#000000")
        }

        let r = samplePixelBuf[0]
        let g = samplePixelBuf[1]
        let b = samplePixelBuf[2]
        let color = NSColor(srgbRed: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1.0)
        let formatted: String
        switch colorSampleFormat {
        case .hex:
            formatted = String(format: "#%02X%02X%02X", r, g, b)
        case .rgb:
            formatted = "rgb(\(r), \(g), \(b))"
        case .hsl:
            let (h, s, l) = Self.rgbToHsl(r: r, g: g, b: b)
            formatted = "hsl(\(h), \(s)%, \(l)%)"
        }
        return (color, formatted)
    }

    private static func rgbToHsl(r: UInt8, g: UInt8, b: UInt8) -> (Int, Int, Int) {
        let rf = Double(r) / 255.0
        let gf = Double(g) / 255.0
        let bf = Double(b) / 255.0
        let maxC = max(rf, max(gf, bf))
        let minC = min(rf, min(gf, bf))
        let l = (maxC + minC) / 2.0
        let d = maxC - minC
        if d < 1e-6 {
            return (0, 0, Int(round(l * 100.0)))
        }
        let s = l > 0.5 ? d / (2.0 - maxC - minC) : d / (maxC + minC)
        var h: Double
        if maxC == rf {
            h = (gf - bf) / d + (gf < bf ? 6.0 : 0.0)
        } else if maxC == gf {
            h = (bf - rf) / d + 2.0
        } else {
            h = (rf - gf) / d + 4.0
        }
        h /= 6.0
        return (Int(round(h * 360.0)) % 360, Int(round(s * 100.0)), Int(round(l * 100.0)))
    }
}

/// Custom-drawn AppKit pill button with symmetrical horizontal padding
/// and compact 4pt icon-to-text spacing (avoiding AppKit `.imageLeading` bezel asymmetry).
private final class RightClickIconButton: NSButton {
    var onRightClick: ((NSEvent) -> Void)?

    override func rightMouseDown(with event: NSEvent) {
        if let onRightClick {
            onRightClick(event)
        } else {
            super.rightMouseDown(with: event)
        }
    }
}

private final class HudPillButton: NSButton {
    private static let horizontalPadding: CGFloat = 9
    private static let iconTitleGap: CGFloat = 4

    private let pillTitle: String
    private let isPrimaryAccent: Bool
    private let titleAttrs: [NSAttributedString.Key: Any]
    private let iconImage: NSImage?
    private let iconSize: CGSize
    private let textSize: CGSize
    private var isHovered = false
    private var trackingRef: NSTrackingArea?
    var onRightClick: ((NSEvent) -> Void)?

    let idealWidth: CGFloat

    override var isFlipped: Bool { true }

    override func rightMouseDown(with event: NSEvent) {
        if let onRightClick {
            onRightClick(event)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    init(
        symbol: String,
        title: String,
        tooltip: String,
        isPrimaryAccent: Bool,
        target: AnyObject?,
        action: Selector?
    ) {
        self.pillTitle = title
        self.isPrimaryAccent = isPrimaryAccent

        let fgColor: NSColor = isPrimaryAccent ? .white : NSColor.white.withAlphaComponent(0.92)
        let weight: NSFont.Weight = isPrimaryAccent ? .semibold : .medium
        let font = NSFont.systemFont(ofSize: 12, weight: weight)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: fgColor
        ]
        self.titleAttrs = attrs

        let symConfig = NSImage.SymbolConfiguration(pointSize: 11.5, weight: weight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [fgColor]))
        let resolvedIcon = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(symConfig)
        self.iconImage = resolvedIcon
        self.iconSize = resolvedIcon?.size ?? CGSize(width: 12, height: 12)
        self.textSize = (title as NSString).size(withAttributes: attrs)
        self.idealWidth = ceil(
            Self.horizontalPadding + self.iconSize.width + Self.iconTitleGap + self.textSize.width + Self.horizontalPadding
        )

        super.init(frame: NSRect(x: 0, y: 0, width: idealWidth, height: 28))
        self.isBordered = false
        self.title = ""
        self.image = nil
        self.target = target
        self.action = action
        self.toolTip = tooltip
        self.wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let bgPath = NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6)
        if isPrimaryAccent {
            let start = DesignTokens.Aurora.start.resolved(isDark: true)
            let mid = DesignTokens.Aurora.mid.resolved(isDark: true)
            let end = DesignTokens.Aurora.end.resolved(isDark: true)
            let gradient = NSGradient(colors: [start, mid, end])
            gradient?.draw(in: bgPath, angle: 0)
            if isHighlighted {
                NSColor.black.withAlphaComponent(0.16).setFill()
                bgPath.fill()
            } else if isHovered {
                NSColor.white.withAlphaComponent(0.10).setFill()
                bgPath.fill()
            }
        } else if isHighlighted || isHovered {
            NSColor.white.withAlphaComponent(isHighlighted ? 0.20 : 0.12).setFill()
            bgPath.fill()
        }

        if let iconImage {
            let iconY = (bounds.height - iconSize.height) / 2.0
            let iconRect = NSRect(x: Self.horizontalPadding, y: iconY, width: iconSize.width, height: iconSize.height)
            iconImage.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
        }

        let textX = Self.horizontalPadding + iconSize.width + Self.iconTitleGap
        let textY = (bounds.height - textSize.height) / 2.0 - 0.5
        (pillTitle as NSString).draw(at: NSPoint(x: textX, y: textY), withAttributes: titleAttrs)
    }
}

// MARK: - Zero-Backing-Store Subviews for ScreenshotOverlayNSView

/// Non-flipped layer-hosting NSView displaying the frozen Retina `CGImage` directly via `CALayer.contents`
/// without overriding `draw(_:)`, saving an entire 35-60 MB full-screen `CABackingStore`.
private final class PassThroughFrozenImageView: NSView {
    private let imageLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        imageLayer.isGeometryFlipped = false
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .nearest
        self.layer = imageLayer
        self.wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setImage(_ image: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        CATransaction.commit()
    }

    func clearImage() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = nil
        CATransaction.commit()
    }
}

/// Flipped transparent container for vector `CAShapeLayer` overlays (zero backing store).
private final class PassThroughFlippedView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Non-flipped transparent container matching standard `NSVisualEffectView` subview coordinates.
private final class PassThroughUnflippedView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Annotation drawing layer strictly sized to `cutoutRect` and hidden when empty,
/// so screenshots without annotations allocate 0 bytes of annotation backing store.
private final class PassThroughAnnotationView: NSView {
    private var committed: [AnnotationItem] = []
    private var preview: AnnotationItem?
    private var mosaicImage: CGImage?
    private var overlayBounds: CGRect = .zero
    private var cutoutOrigin: CGPoint = .zero

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(
        committed: [AnnotationItem],
        preview: AnnotationItem?,
        mosaicImage: CGImage?,
        overlayBounds: CGRect,
        cutoutOrigin: CGPoint
    ) {
        self.committed = committed
        self.preview = preview
        self.mosaicImage = mosaicImage
        self.overlayBounds = overlayBounds
        self.cutoutOrigin = cutoutOrigin
        needsDisplay = true
    }

    func clear() {
        committed.removeAll(keepingCapacity: false)
        preview = nil
        mosaicImage = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.translateBy(x: -cutoutOrigin.x, y: -cutoutOrigin.y)
        var all = committed
        if let preview {
            all.append(preview)
        }
        let cutoutBounds = CGRect(origin: cutoutOrigin, size: bounds.size)
        AnnotationRenderer.drawAll(
            all,
            in: ctx,
            canvasBounds: cutoutBounds,
            mosaicImage: mosaicImage,
            mosaicBounds: overlayBounds
        )
        ctx.restoreGState()
    }
}

/// Compact pill showing window name & pixel dimensions above the active selection.
private final class PassThroughBadgeView: NSView {
    private static let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold),
        .foregroundColor: NSColor.white
    ]
    private var text: String = ""
    private var cachedSize: CGSize = .zero

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    @discardableResult
    func update(text: String) -> CGSize {
        if text != self.text {
            self.text = text
            let sz = (text as NSString).size(withAttributes: Self.attrs)
            cachedSize = CGSize(width: ceil(sz.width) + 16, height: 22)
            needsDisplay = true
        }
        return cachedSize
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, !text.isEmpty else { return }
        let pillPath = CGPath(roundedRect: bounds, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.76).cgColor)
        ctx.addPath(pillPath)
        ctx.fillPath()
        (text as NSString).draw(at: CGPoint(x: 8, y: 3.5), withAttributes: Self.attrs)
    }
}

/// Top-center translucent hint pill shown during initial window-hover phase.
private final class PassThroughHintBannerView: NSView {
    private static let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
        .foregroundColor: NSColor.white.withAlphaComponent(0.95)
    ]
    private var text: String = ""
    private(set) var preferredSize: CGSize = .zero

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(text: String) {
        self.text = text
        let sz = (text as NSString).size(withAttributes: Self.attrs)
        preferredSize = CGSize(width: ceil(sz.width) + 24, height: 28)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, !text.isEmpty else { return }
        let path = CGPath(roundedRect: bounds, cornerWidth: 14, cornerHeight: 14, transform: nil)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.72).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        (text as NSString).draw(at: CGPoint(x: 12, y: 6), withAttributes: Self.attrs)
    }
}

/// 158x152 pt pixel magnifier loupe with HEX/RGB/HSL color swatch and pixel coordinates.
private final class PassThroughLoupeView: NSView {
    private static let hexAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
        .foregroundColor: NSColor.white
    ]
    private static let coordAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 9.5, weight: .regular),
        .foregroundColor: NSColor.white.withAlphaComponent(0.72)
    ]

    private var zoomed: CGImage?
    private var color: NSColor = .black
    private var colorLabel: String = "#000000"
    private var pxX: Int = 0
    private var pxY: Int = 0
    private var hint: String = ""

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(zoomed: CGImage?, color: NSColor, colorLabel: String, pxX: Int, pxY: Int, hint: String) {
        self.zoomed = zoomed
        self.color = color
        self.colorLabel = colorLabel
        self.pxX = pxX
        self.pxY = pxY
        self.hint = hint
        needsDisplay = true
    }

    func clear() {
        zoomed = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let loupeW = bounds.width
        let gridH: CGFloat = 99
        let gridRect = CGRect(x: 0, y: 0, width: loupeW, height: gridH)

        ctx.saveGState()
        let clipPath = CGPath(roundedRect: bounds, cornerWidth: 9, cornerHeight: 9, transform: nil)
        ctx.addPath(clipPath)
        ctx.clip()

        ctx.setFillColor(NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.92).cgColor)
        ctx.fill(bounds)

        if let zoomed {
            ctx.saveGState()
            ctx.interpolationQuality = .none
            ctx.translateBy(x: 0, y: gridRect.minY + gridRect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(zoomed, in: gridRect)
            ctx.restoreGState()
        }

        let cellW = loupeW / 11.0
        let cellH = gridH / 9.0
        let centerCell = CGRect(x: 5 * cellW, y: 4 * cellH, width: cellW, height: cellH)
        ctx.setStrokeColor(NSColor(srgbRed: 0.16, green: 0.45, blue: 0.99, alpha: 0.95).cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(centerCell)

        let swatchRect = CGRect(x: 8, y: gridRect.maxY + 8, width: 13, height: 13)
        ctx.setFillColor(color.cgColor)
        ctx.fill(swatchRect)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.55).cgColor)
        ctx.setLineWidth(0.75)
        ctx.stroke(swatchRect)

        (colorLabel as NSString).draw(at: CGPoint(x: 26, y: gridRect.maxY + 7), withAttributes: Self.hexAttrs)
        ("(\(pxX), \(pxY))" as NSString).draw(at: CGPoint(x: 8, y: gridRect.maxY + 25), withAttributes: Self.coordAttrs)
        if !hint.isEmpty {
            (hint as NSString).draw(at: CGPoint(x: 8, y: gridRect.maxY + 37), withAttributes: Self.coordAttrs)
        }
        ctx.restoreGState()

        ctx.saveGState()
        let borderPath = CGPath(roundedRect: bounds, cornerWidth: 9, cornerHeight: 9, transform: nil)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.32).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(borderPath)
        ctx.strokePath()
        ctx.restoreGState()
    }
}
