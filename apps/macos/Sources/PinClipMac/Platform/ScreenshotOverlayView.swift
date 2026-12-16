import AppKit
import Carbon
import CoreGraphics

struct ScreenshotCapturePayload {
    let rect: CGRect
    let annotations: [AnnotationItem]
    let mosaicImage: CGImage?
}

enum ScreenshotOverlayAction {
    case pin(ScreenshotCapturePayload)
    case translate(ScreenshotCapturePayload)
    case save(ScreenshotCapturePayload)
    case copy(ScreenshotCapturePayload)
    case copyColor(String)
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

    private let snapshot: FrozenScreenSnapshot
    private let isChinese: Bool
    private let autoTranslateMode: Bool
    private let onAction: (ScreenshotOverlayAction) -> Void

    // Zero-copy pixel backing for O(1) color sampling under magnifier
    private let pixelData: CFData?
    private let pixelBytesPerRow: Int
    private let pixelBytesPerPixel: Int
    private let isBGRA: Bool

    // Selection & hover state
    private var phase: Phase = .hovering
    private var cursorPt: CGPoint = .zero
    private var hoveredCandidate: WindowSnapCandidate?
    private var pendingClickDownPt: CGPoint?
    private var pendingClickCandidate: WindowSnapCandidate?
    private var trackingAreaRef: NSTrackingArea?

    // Inline annotation state (view-point top-left coordinates)
    private var activeTool: AnnotationTool? = nil
    private var activeColorIndex: Int = 0
    private var activeStrokeIndex: Int = 1
    private var committedAnnotations: [AnnotationItem] = []
    private var redoAnnotations: [AnnotationItem] = []
    private var activePreviewAnnotation: AnnotationItem?
    private var cachedMosaicImage: CGImage?

    // Inline native text field when `.text` tool is used
    private weak var inlineTextField: NSTextField?
    private var inlineTextOrigin: CGPoint?
    private var isCancellingInlineText = false

    // Floating frosted HUD toolbars shown in `.selected` phase
    private let actionBar = NSVisualEffectView()
    private let styleBar = NSVisualEffectView()
    private var toolButtons: [AnnotationTool: NSButton] = [:]
    private var undoButton: NSButton!
    private var redoButton: NSButton!
    private var colorButtons: [NSButton] = []
    private var strokeButtons: [NSButton] = []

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
            cancelInlineTextInput()
            NSCursor.arrow.set()
        }
    }

    init(
        frame: NSRect,
        snapshot: FrozenScreenSnapshot,
        isChinese: Bool,
        autoTranslateMode: Bool,
        onAction: @escaping (ScreenshotOverlayAction) -> Void
    ) {
        self.snapshot = snapshot
        self.isChinese = isChinese
        self.autoTranslateMode = autoTranslateMode
        self.onAction = onAction

        let img = snapshot.image
        self.pixelData = img.dataProvider?.data
        self.pixelBytesPerRow = img.bytesPerRow
        self.pixelBytesPerPixel = max(img.bitsPerPixel / 8, 4)
        let alphaInfo = img.alphaInfo
        let byteOrder = img.bitmapInfo.intersection(.byteOrderMask)
        self.isBGRA = (byteOrder == .byteOrder32Little) && (alphaInfo == .premultipliedFirst || alphaInfo == .first || alphaInfo == .noneSkipFirst)

        super.init(frame: frame)
        wantsLayer = true
        setupActionBar()
        setupStyleBar()

        // Seed initial cursor position immediately so hover highlight appears without waiting for first move
        let screenOrigin = snapshot.screen.frame.origin
        let mouseGlobal = NSEvent.mouseLocation
        let localX = mouseGlobal.x - screenOrigin.x
        let localY = snapshot.screen.frame.height - (mouseGlobal.y - screenOrigin.y)
        cursorPt = CGPoint(x: localX, y: localY)
        hoveredCandidate = hitWindowCandidate(at: cursorPt)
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
        var xCursor: CGFloat = 6

        // 1. Inline annotation tools: Rect, Arrow, Pen, Mosaic, Text
        let toolSpecs: [(tool: AnnotationTool, icon: String, tip: L10nText, tag: Int)] = [
            (.rect, PinClipIcons.toolRect, L10n.Editor.toolRect, 0),
            (.arrow, PinClipIcons.toolArrow, L10n.Editor.toolArrow, 1),
            (.pen, PinClipIcons.toolPen, L10n.Editor.toolPen, 2),
            (.mosaic, PinClipIcons.toolMosaic, L10n.Editor.toolMosaic, 3),
            (.text, PinClipIcons.toolText, L10n.Editor.toolText, 4)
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

        // 3. Output actions: Pin, Translate, Save, Copy, Cancel
        let outputSpecs: [(icon: String, title: String, tip: L10nText, primary: Bool, selector: Selector)] = [
            (PinClipIcons.pin, L10n.Capture.actionPin.resolve(isChinese: isChinese), L10n.Capture.actionPin, false, #selector(tapPin)),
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
        addSubview(actionBar)
        refreshToolbarState()
    }

    private func setupStyleBar() {
        configureHudBar(styleBar, cornerRadius: 9)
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
        addSubview(styleBar)
        refreshStyleBarState()
    }

    private func refreshToolbarState() {
        let activeBg = NSColor.controlAccentColor.cgColor
        for (tool, btn) in toolButtons {
            let isSelected = (tool == activeTool)
            btn.layer?.backgroundColor = isSelected ? activeBg : NSColor.clear.cgColor
            btn.contentTintColor = isSelected ? .white : NSColor.white.withAlphaComponent(0.9)
        }

        let canUndo = !committedAnnotations.isEmpty
        let canRedo = !redoAnnotations.isEmpty
        undoButton.isEnabled = canUndo
        undoButton.alphaValue = canUndo ? 1.0 : 0.32
        redoButton.isEnabled = canRedo
        redoButton.alphaValue = canRedo ? 1.0 : 0.32

        refreshStyleBarState()
    }

    private func refreshStyleBarState() {
        let isMosaic = (activeTool == .mosaic)
        for (idx, btn) in colorButtons.enumerated() {
            let selected = (idx == activeColorIndex) && !isMosaic
            btn.isEnabled = !isMosaic
            btn.alphaValue = isMosaic ? 0.25 : 1.0
            btn.layer?.borderWidth = selected ? 2.2 : 0.75
            btn.layer?.borderColor = selected
                ? NSColor.white.cgColor
                : NSColor.white.withAlphaComponent(0.35).cgColor
        }

        for (idx, btn) in strokeButtons.enumerated() {
            let selected = (idx == activeStrokeIndex)
            btn.layer?.backgroundColor = selected
                ? NSColor.controlAccentColor.cgColor
                : NSColor.white.withAlphaComponent(0.08).cgColor
        }
    }

    private func updateToolbarsVisibility() {
        guard case .selected(let rect) = phase else {
            actionBar.isHidden = true
            styleBar.isHidden = true
            return
        }

        actionBar.isHidden = false
        let showStyle = (activeTool != nil)
        styleBar.isHidden = !showStyle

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
        if showStyle {
            let styleX = min(max(margin, barX), bounds.width - styleW - margin)
            styleBar.frame = NSRect(x: round(styleX), y: round(styleY), width: styleW, height: styleH)
        }
    }

    private func isPointInToolbars(_ pt: CGPoint) -> Bool {
        if !actionBar.isHidden && actionBar.frame.contains(pt) { return true }
        if !styleBar.isHidden && styleBar.frame.contains(pt) { return true }
        return false
    }

    // MARK: - CoreGraphics 120fps Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 1. Draw frozen Retina display image right-side-up inside flipped NSView
        ctx.saveGState()
        ctx.interpolationQuality = .none
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(snapshot.image, in: bounds)
        ctx.restoreGState()

        // 2. Determine active cutout rect
        let cutoutRect: CGRect?
        let highlightLabel: String?
        switch phase {
        case .hovering:
            cutoutRect = hoveredCandidate?.rect
            highlightLabel = hoveredCandidate?.displayLabel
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

        // 3. Draw committed & in-progress inline annotations clipped cleanly inside cutoutRect
        if let rect = cutoutRect, (!committedAnnotations.isEmpty || activePreviewAnnotation != nil) {
            ctx.saveGState()
            ctx.clip(to: rect)
            for item in committedAnnotations {
                AnnotationRenderer.draw(item, in: ctx, mosaicImage: cachedMosaicImage, mosaicBounds: bounds)
            }
            if let preview = activePreviewAnnotation {
                AnnotationRenderer.draw(preview, in: ctx, mosaicImage: cachedMosaicImage, mosaicBounds: bounds)
            }
            ctx.restoreGState()
        }

        // 4. Dim everything outside cutout using CoreGraphics even-odd rule
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.42).cgColor)
        let dimPath = CGMutablePath()
        dimPath.addRect(bounds)
        if let rect = cutoutRect, rect.width >= 2, rect.height >= 2 {
            dimPath.addRect(rect)
        }
        ctx.addPath(dimPath)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        // 5. Draw crisp highlight outline, handles, and dimension badge
        if let rect = cutoutRect, rect.width >= 2, rect.height >= 2 {
            drawSelectionChrome(ctx: ctx, rect: rect, label: highlightLabel)
        }

        // 6. Draw 120fps Pixel Magnifier Loupe during hovering / dragging / resizing
        switch phase {
        case .hovering, .draggingNew, .resizingSelection:
            drawMagnifierLoupe(ctx: ctx, at: cursorPt)
        default:
            break
        }

        // 7. Top-center subtle hint banner during initial hover
        if case .hovering = phase {
            drawTopHintBanner(ctx: ctx)
        }
    }

    private func drawSelectionChrome(ctx: CGContext, rect: CGRect, label: String?) {
        let accent = NSColor(srgbRed: 0.16, green: 0.45, blue: 0.99, alpha: 1.0)

        ctx.saveGState()
        ctx.setStrokeColor(accent.cgColor)
        ctx.setLineWidth(2.0)
        ctx.stroke(rect.insetBy(dx: -1, dy: -1))
        ctx.restoreGState()

        // Draw 8 resize handles in `.selected` phase
        if case .selected = phase {
            for handle in ResizeHandle.allCases {
                let pt = handlePoint(for: handle, in: rect)
                let dotRect = CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8)
                ctx.saveGState()
                ctx.setFillColor(NSColor.white.cgColor)
                ctx.setStrokeColor(accent.cgColor)
                ctx.setLineWidth(1.5)
                ctx.fillEllipse(in: dotRect)
                ctx.strokeEllipse(in: dotRect)
                ctx.restoreGState()
            }
        }

        // Dimension & window name pill above top-left of selection
        let pxW = Int(round(rect.width * snapshot.backingScale))
        let pxH = Int(round(rect.height * snapshot.backingScale))
        let badgeText: String
        if let label, !label.isEmpty {
            let short = label.count > 28 ? String(label.prefix(27)) + "…" : label
            badgeText = "\(short)  ·  \(pxW) × \(pxH)"
        } else {
            badgeText = "\(pxW) × \(pxH)"
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let textSize = (badgeText as NSString).size(withAttributes: attrs)
        let pillW = ceil(textSize.width) + 16
        let pillH: CGFloat = 22
        let pillX = min(max(6, rect.minX), bounds.width - pillW - 6)
        let pillY = rect.minY >= pillH + 10 ? rect.minY - pillH - 6 : rect.minY + 6
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)

        ctx.saveGState()
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.76).cgColor)
        ctx.addPath(pillPath)
        ctx.fillPath()
        ctx.restoreGState()

        (badgeText as NSString).draw(
            at: CGPoint(x: pillRect.minX + 8, y: pillRect.minY + 3.5),
            withAttributes: attrs
        )
    }

    private func drawMagnifierLoupe(ctx: CGContext, at pt: CGPoint) {
        let loupeW: CGFloat = 132
        let gridH: CGFloat = 99   // 11x9 pixel cells at ~11pt each
        let infoH: CGFloat = 42
        let totalH = gridH + infoH
        let offset: CGFloat = 20

        var x = pt.x + offset
        var y = pt.y + offset
        if x + loupeW > bounds.width - 10 { x = pt.x - loupeW - offset }
        if y + totalH > bounds.height - 10 { y = pt.y - totalH - offset }
        let loupeRect = CGRect(x: round(x), y: round(y), width: loupeW, height: totalH)
        let gridRect = CGRect(x: loupeRect.minX, y: loupeRect.minY, width: loupeW, height: gridH)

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

        ctx.saveGState()
        let clipPath = CGPath(roundedRect: loupeRect, cornerWidth: 9, cornerHeight: 9, transform: nil)
        ctx.addPath(clipPath)
        ctx.clip()

        ctx.setFillColor(NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.92).cgColor)
        ctx.fill(loupeRect)

        if let zoomed = snapshot.image.cropping(to: cropRect) {
            ctx.saveGState()
            ctx.interpolationQuality = .none
            ctx.translateBy(x: 0, y: gridRect.minY + gridRect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(zoomed, in: gridRect)
            ctx.restoreGState()
        }

        let cellW = loupeW / 11.0
        let cellH = gridH / 9.0
        let centerCell = CGRect(
            x: gridRect.minX + 5 * cellW,
            y: gridRect.minY + 4 * cellH,
            width: cellW,
            height: cellH
        )
        ctx.setStrokeColor(NSColor(srgbRed: 0.16, green: 0.45, blue: 0.99, alpha: 0.95).cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(centerCell)

        let sampled = samplePixelColor(pxX: pxX, pxY: pxY)
        let swatchRect = CGRect(x: loupeRect.minX + 9, y: gridRect.maxY + 13, width: 15, height: 15)
        ctx.setFillColor(sampled.nsColor.cgColor)
        ctx.fill(swatchRect)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.55).cgColor)
        ctx.setLineWidth(0.75)
        ctx.stroke(swatchRect)

        let hexAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let coordAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.72)
        ]
        (sampled.hex as NSString).draw(at: CGPoint(x: loupeRect.minX + 30, y: gridRect.maxY + 6), withAttributes: hexAttrs)
        ("(\(pxX), \(pxY))" as NSString).draw(at: CGPoint(x: loupeRect.minX + 30, y: gridRect.maxY + 22), withAttributes: coordAttrs)

        ctx.restoreGState()

        ctx.saveGState()
        let borderPath = CGPath(roundedRect: loupeRect, cornerWidth: 9, cornerHeight: 9, transform: nil)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.32).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(borderPath)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawTopHintBanner(ctx: CGContext) {
        let hint = L10n.Capture.hintSelect.resolve(isChinese: isChinese)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.95)
        ]
        let sz = (hint as NSString).size(withAttributes: attrs)
        let w = ceil(sz.width) + 24
        let h: CGFloat = 28
        let rect = CGRect(x: round((bounds.width - w) / 2), y: 18, width: w, height: h)

        ctx.saveGState()
        let path = CGPath(roundedRect: rect, cornerWidth: 14, cornerHeight: 14, transform: nil)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.72).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()

        (hint as NSString).draw(at: CGPoint(x: rect.minX + 12, y: rect.minY + 6), withAttributes: attrs)
    }

    // MARK: - Pointer & Keyboard Interaction

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        cursorPt = pt

        switch phase {
        case .hovering:
            hoveredCandidate = hitWindowCandidate(at: pt)
            NSCursor.crosshair.set()
            needsDisplay = true

        case .selected(let rect):
            if isPointInToolbars(pt) {
                NSCursor.arrow.set()
            } else if hitResizeHandle(at: pt, in: rect) != nil {
                NSCursor.crosshair.set()
            } else if rect.contains(pt) {
                if let tool = activeTool {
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
            pendingClickDownPt = pt
            pendingClickCandidate = hoveredCandidate

        case .selected(let rect):
            if inlineTextField != nil {
                commitInlineTextIfNeeded()
                // If user clicked outside the rect just to finish typing, don't start another action
                if !rect.contains(pt) { return }
            }

            // Always allow resizing via the 8 handles even when an annotation tool is active
            if let handle = hitResizeHandle(at: pt, in: rect) {
                phase = .resizingSelection(initialRect: rect, handle: handle, startPt: pt)
                updateToolbarsVisibility()
                needsDisplay = true
                return
            }

            if rect.contains(pt) {
                if let tool = activeTool {
                    if tool == .text {
                        beginInlineTextInput(at: pt, in: rect)
                        return
                    }
                    if tool == .mosaic {
                        ensureMosaicImage()
                    }
                    phase = .drawingAnnotation(rect: rect, tool: tool, startPt: pt, points: [pt])
                    activePreviewAnnotation = nil
                    return
                }

                // No active annotation tool: double-click copies immediately, drag moves selection
                if event.clickCount == 2 {
                    emitSelectedAction { .copy($0) }
                    return
                }
                NSCursor.closedHand.set()
                phase = .movingSelection(initialRect: rect, startPt: pt)
                updateToolbarsVisibility()
                needsDisplay = true
                return
            }

            // Clicking outside starts a fresh selection only when not actively annotating
            if activeTool == nil && committedAnnotations.isEmpty {
                pendingClickDownPt = pt
                pendingClickCandidate = hitWindowCandidate(at: pt)
                phase = .hovering
                updateToolbarsVisibility()
                needsDisplay = true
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
            if let start = pendingClickDownPt, hypot(pt.x - start.x, pt.y - start.y) >= 4 {
                phase = .draggingNew(anchor: start, current: pt)
                pendingClickDownPt = nil
                pendingClickCandidate = nil
                needsDisplay = true
            }

        case .draggingNew(let anchor, _):
            phase = .draggingNew(anchor: anchor, current: pt)
            needsDisplay = true

        case .movingSelection(let initialRect, let startPt):
            let dx = pt.x - startPt.x
            let dy = pt.y - startPt.y
            let nextX = min(max(0, initialRect.origin.x + dx), bounds.width - initialRect.width)
            let nextY = min(max(0, initialRect.origin.y + dy), bounds.height - initialRect.height)
            let moved = CGRect(x: nextX, y: nextY, width: initialRect.width, height: initialRect.height)
            phase = .movingSelection(initialRect: moved, startPt: pt)
            needsDisplay = true

        case .resizingSelection(let initialRect, let handle, let startPt):
            let resized = applyResize(rect: initialRect, handle: handle, delta: CGPoint(x: pt.x - startPt.x, y: pt.y - startPt.y))
            phase = .resizingSelection(initialRect: resized, handle: handle, startPt: pt)
            needsDisplay = true

        case .drawingAnnotation(let rect, let tool, let startPt, var points):
            let clamped = CGPoint(
                x: min(max(rect.minX, pt.x), rect.maxX),
                y: min(max(rect.minY, pt.y), rect.maxY)
            )
            let stroke = activeStrokeWidth

            switch tool {
            case .rect:
                let r = normalizedRect(startPt, clamped)
                activePreviewAnnotation = .rect(r, activeColor, stroke)

            case .arrow:
                activePreviewAnnotation = .arrow(startPt, clamped, activeColor, stroke)

            case .pen:
                if let last = points.last, hypot(clamped.x - last.x, clamped.y - last.y) >= 1.5 {
                    points.append(clamped)
                }
                phase = .drawingAnnotation(rect: rect, tool: tool, startPt: startPt, points: points)
                activePreviewAnnotation = .pen(points, activeColor, stroke)

            case .mosaic:
                if let last = points.last, hypot(clamped.x - last.x, clamped.y - last.y) >= 2.0 {
                    points.append(clamped)
                }
                phase = .drawingAnnotation(rect: rect, tool: tool, startPt: startPt, points: points)
                activePreviewAnnotation = .mosaic(points, stroke * 3.8)

            case .text:
                break
            }
            needsDisplay = true

        case .selected:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = clampedPoint(convert(event.locationInWindow, from: nil))
        cursorPt = pt

        switch phase {
        case .hovering:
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
                needsDisplay = true
            }

        case .movingSelection(let rect, _):
            NSCursor.openHand.set()
            phase = .selected(rect)
            updateToolbarsVisibility()
            needsDisplay = true

        case .resizingSelection(let rect, _, _):
            phase = .selected(rect)
            updateToolbarsVisibility()
            needsDisplay = true

        case .drawingAnnotation(let rect, _, _, _):
            if let item = activePreviewAnnotation {
                commitAnnotation(item)
            }
            activePreviewAnnotation = nil
            phase = .selected(rect)
            needsDisplay = true

        case .selected:
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if inlineTextField != nil {
            cancelInlineTextInput()
            return
        }

        switch phase {
        case .selected:
            if activeTool != nil {
                // First right-click exits active annotation tool back to selection mode
                setActiveTool(nil)
            } else {
                // Second right-click resets selection back to hover
                committedAnnotations.removeAll()
                redoAnnotations.removeAll()
                activePreviewAnnotation = nil
                refreshToolbarState()
                phase = .hovering
                hoveredCandidate = hitWindowCandidate(at: cursorPt)
                updateToolbarsVisibility()
                needsDisplay = true
            }
        default:
            onAction(.cancel)
        }
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        switch Int(event.keyCode) {
        case kVK_Escape:
            if inlineTextField != nil {
                cancelInlineTextInput()
            } else {
                onAction(.cancel)
            }

        // Undo / Redo
        case kVK_ANSI_Z where mods == .command:
            undoAnnotation()

        case kVK_ANSI_Z where mods == [.command, .shift]:
            redoAnnotation()

        // Inline tool hotkeys (1-5)
        case kVK_ANSI_1 where mods.isEmpty:
            if case .selected = phase { toggleAnnotationTool(.rect) }
        case kVK_ANSI_2 where mods.isEmpty:
            if case .selected = phase { toggleAnnotationTool(.arrow) }
        case kVK_ANSI_3 where mods.isEmpty:
            if case .selected = phase { toggleAnnotationTool(.pen) }
        case kVK_ANSI_4 where mods.isEmpty:
            if case .selected = phase { toggleAnnotationTool(.mosaic) }
        case kVK_ANSI_5 where mods.isEmpty:
            if case .selected = phase { toggleAnnotationTool(.text) }

        // Color picker in hovering, Copy in selected
        case kVK_ANSI_C where mods.isEmpty:
            if case .hovering = phase {
                let scaleX = CGFloat(snapshot.image.width) / max(bounds.width, 1)
                let scaleY = CGFloat(snapshot.image.height) / max(bounds.height, 1)
                let sampled = samplePixelColor(
                    pxX: Int(floor(cursorPt.x * scaleX)),
                    pxY: Int(floor(cursorPt.y * scaleY))
                )
                onAction(.copyColor(sampled.hex))
            } else if case .selected = phase {
                emitSelectedAction { .copy($0) }
            }

        case kVK_ANSI_C where mods.contains(.command):
            if case .selected = phase { emitSelectedAction { .copy($0) } }

        case kVK_Return:
            if case .selected = phase { emitSelectedAction { .copy($0) } }

        case kVK_ANSI_P where mods.isEmpty:
            if case .selected = phase { emitSelectedAction { .pin($0) } }

        case kVK_ANSI_T where mods.isEmpty:
            if case .selected = phase { emitSelectedAction { .translate($0) } }

        case kVK_ANSI_S where mods.contains(.command):
            if case .selected = phase { emitSelectedAction { .save($0) } }

        default:
            super.keyDown(with: event)
        }
    }

    private func finalizeSelection(_ rect: CGRect) {
        if autoTranslateMode {
            let payload = ScreenshotCapturePayload(rect: rect, annotations: [], mosaicImage: nil)
            onAction(.translate(payload))
            return
        }
        phase = .selected(rect)
        updateToolbarsVisibility()
        needsDisplay = true
    }

    // MARK: - Inline Annotation State & Text Input

    private func ensureMosaicImage() {
        if cachedMosaicImage == nil {
            cachedMosaicImage = AnnotationRenderer.makeMosaicImage(from: snapshot.image)
        }
    }

    private func toggleAnnotationTool(_ tool: AnnotationTool) {
        commitInlineTextIfNeeded()
        setActiveTool(activeTool == tool ? nil : tool)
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
        refreshToolbarState()
        needsDisplay = true
    }

    private func undoAnnotation() {
        commitInlineTextIfNeeded()
        guard let last = committedAnnotations.popLast() else { return }
        redoAnnotations.append(last)
        refreshToolbarState()
        needsDisplay = true
    }

    private func redoAnnotation() {
        commitInlineTextIfNeeded()
        guard let next = redoAnnotations.popLast() else { return }
        committedAnnotations.append(next)
        refreshToolbarState()
        needsDisplay = true
    }

    private func beginInlineTextInput(at pt: CGPoint, in rect: CGRect) {
        cancelInlineTextInput()

        let fontSize = max(14, activeStrokeWidth * 3.4)
        let fieldH = fontSize + 12
        let maxW = max(110, rect.maxX - pt.x - 8)
        let width = min(260, maxW)
        let originX = min(pt.x, max(rect.minX + 4, rect.maxX - width - 4))
        let originY = min(max(rect.minY + 4, pt.y - fontSize * 0.5), max(rect.minY + 4, rect.maxY - fieldH - 4))

        let field = NSTextField(frame: NSRect(x: originX, y: originY, width: width, height: fieldH))
        field.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        field.textColor = activeColor
        field.backgroundColor = NSColor.black.withAlphaComponent(0.62)
        field.drawsBackground = true
        field.isBordered = false
        field.isBezeled = false
        field.focusRingType = .none
        field.wantsLayer = true
        field.layer?.cornerRadius = 5
        field.layer?.borderWidth = 1.25
        field.layer?.borderColor = activeColor.cgColor
        field.placeholderString = L10n.Capture.textPlaceholder.resolve(isChinese: isChinese)
        field.delegate = self

        addSubview(field)
        inlineTextField = field
        inlineTextOrigin = CGPoint(x: originX + 3, y: originY + 3)
        window?.makeFirstResponder(field)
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
        let fontSize = max(14, activeStrokeWidth * 3.4)

        isCancellingInlineText = true
        field.delegate = nil
        field.removeFromSuperview()
        inlineTextField = nil
        inlineTextOrigin = nil
        isCancellingInlineText = false
        window?.makeFirstResponder(self)

        if !text.isEmpty {
            commitAnnotation(.text(origin, text, activeColor, fontSize))
        }
    }

    private func cancelInlineTextInput() {
        guard let field = inlineTextField else { return }
        isCancellingInlineText = true
        field.delegate = nil
        field.removeFromSuperview()
        inlineTextField = nil
        inlineTextOrigin = nil
        isCancellingInlineText = false
        window?.makeFirstResponder(self)
    }

    private func emitSelectedAction(_ builder: (ScreenshotCapturePayload) -> ScreenshotOverlayAction) {
        commitInlineTextIfNeeded()
        guard case .selected(let rect) = phase else { return }
        let payload = ScreenshotCapturePayload(
            rect: rect,
            annotations: committedAnnotations,
            mosaicImage: cachedMosaicImage
        )
        onAction(builder(payload))
    }

    // MARK: - Action & Style Bar Handlers

    @objc private func tapAnnotationTool(_ sender: NSButton) {
        let tools: [AnnotationTool] = [.rect, .arrow, .pen, .mosaic, .text]
        guard sender.tag >= 0, sender.tag < tools.count else { return }
        toggleAnnotationTool(tools[sender.tag])
    }

    @objc private func tapColorSwatch(_ sender: NSButton) {
        activeColorIndex = sender.tag
        refreshStyleBarState()
        if let field = inlineTextField {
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
    @objc private func tapTranslate() { emitSelectedAction { .translate($0) } }
    @objc private func tapSave() { emitSelectedAction { .save($0) } }
    @objc private func tapCopy() { emitSelectedAction { .copy($0) } }
    @objc private func tapCancel() { onAction(.cancel) }

    // Standard macOS Edit menu responder targets (routed by NSApp.mainMenu for ⌘Z / ⇧⌘Z / ⌘C)
    @objc func undo(_ sender: Any?) { undoAnnotation() }
    @objc func redo(_ sender: Any?) { redoAnnotation() }
    @objc func copy(_ sender: Any?) {
        if case .selected = phase {
            emitSelectedAction { .copy($0) }
        }
    }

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

    private func samplePixelColor(pxX: Int, pxY: Int) -> (nsColor: NSColor, hex: String) {
        guard let data = pixelData,
              let ptr = CFDataGetBytePtr(data) else {
            return (.black, "#000000")
        }
        let clampedX = min(max(0, pxX), snapshot.image.width - 1)
        let clampedY = min(max(0, pxY), snapshot.image.height - 1)
        let offset = clampedY * pixelBytesPerRow + clampedX * pixelBytesPerPixel
        let totalLen = CFDataGetLength(data)
        guard offset + 3 < totalLen else {
            return (.black, "#000000")
        }

        let r: UInt8
        let g: UInt8
        let b: UInt8
        if isBGRA {
            b = ptr[offset]
            g = ptr[offset + 1]
            r = ptr[offset + 2]
        } else {
            r = ptr[offset]
            g = ptr[offset + 1]
            b = ptr[offset + 2]
        }
        let hex = String(format: "#%02X%02X%02X", r, g, b)
        let color = NSColor(srgbRed: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1.0)
        return (color, hex)
    }
}

/// Custom-drawn AppKit pill button with symmetrical horizontal padding
/// and compact 4pt icon-to-text spacing (avoiding AppKit `.imageLeading` bezel asymmetry).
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

    let idealWidth: CGFloat

    override var isFlipped: Bool { true }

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
            let baseColor = NSColor.controlAccentColor
            let fillColor = isHighlighted
                ? (baseColor.shadow(withLevel: 0.18) ?? baseColor)
                : (isHovered ? (baseColor.highlight(withLevel: 0.12) ?? baseColor) : baseColor)
            fillColor.setFill()
            bgPath.fill()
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
