import AppKit
import SwiftUI

/// High-performance AppKit CoreGraphics annotation canvas:
/// draws only `[cachedCommittedCGImage] + [activeInProgressStroke]` during drags for 120fps responsiveness.
struct AnnotationCanvasView: NSViewRepresentable {
    @ObservedObject var vm: EditorViewModel
    let textPlaceholder: String

    func makeNSView(context: Context) -> AnnotationCanvasNSView {
        AnnotationCanvasNSView(viewModel: vm, textPlaceholder: textPlaceholder)
    }

    func updateNSView(_ nsView: AnnotationCanvasNSView, context: Context) {
        nsView.textPlaceholder = textPlaceholder
        nsView.syncFromViewModel(revision: vm.canvasRevision, ocrActive: vm.isOcrActive)
    }
}

final class AnnotationCanvasNSView: NSView, NSTextFieldDelegate {
    private let vm: EditorViewModel
    var textPlaceholder: String
    private var lastRevision: Int = -1
    private var ocrActive: Bool = false

    private var dragStartImgPt: CGPoint?
    private var dragPointsImg: [CGPoint] = []
    private var activePreviewItem: AnnotationItem?

    private weak var inlineTextField: NSTextField?
    private var inlineTextImgOrigin: CGPoint?
    private var editingTextTarget: (index: Int, origin: CGPoint, color: NSColor, fontSize: CGFloat)?
    private var isCancellingInlineText: Bool = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(viewModel: EditorViewModel, textPlaceholder: String) {
        self.vm = viewModel
        self.textPlaceholder = textPlaceholder
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func syncFromViewModel(revision: Int, ocrActive: Bool) {
        self.ocrActive = ocrActive
        if ocrActive {
            cancelInlineTextInput()
        }
        if revision != lastRevision {
            lastRevision = revision
            needsDisplay = true
        }
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        let cursor: NSCursor = ocrActive ? .arrow : .crosshair
        addCursorRect(bounds, cursor: cursor)
    }

    var currentImageRect: CGRect {
        ImageGeometry.aspectFitRect(
            imageSize: NSSize(width: vm.imageWidth, height: vm.imageHeight),
            in: bounds.size
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let imgRect = currentImageRect
        guard imgRect.width > 1, imgRect.height > 1 else { return }

        // Draw cached committed image (flip inside flipped NSView so CGImage isn't upside down)
        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.translateBy(x: 0, y: imgRect.minY + imgRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(vm.displayCGImage, in: imgRect)
        ctx.restoreGState()

        // Draw ONLY the active in-progress stroke on top in scaled image-pixel space
        if let active = activePreviewItem {
            ctx.saveGState()
            ctx.clip(to: imgRect)
            ctx.translateBy(x: imgRect.minX, y: imgRect.minY)
            ctx.scaleBy(
                x: imgRect.width / CGFloat(vm.imageWidth),
                y: imgRect.height / CGFloat(vm.imageHeight)
            )
            vm.drawAnnotation(active, in: ctx)
            ctx.restoreGState()
        }
    }

    // MARK: - Pointer Handling

    override func mouseDown(with event: NSEvent) {
        guard !ocrActive else { return }
        commitInlineTextIfNeeded()

        let viewPt = convert(event.locationInWindow, from: nil)
        let imgRect = currentImageRect
        guard imgRect.contains(viewPt) else { return }

        let imgPt = viewToImagePoint(viewPt, imgRect: imgRect)

        // Double-clicking an existing text annotation opens it for in-place editing
        if event.clickCount == 2, let hit = vm.hitTextAnnotation(at: imgPt) {
            beginEditingTextAnnotation(hit, imgRect: imgRect)
            return
        }

        if vm.activeTool == .text {
            beginInlineTextInput(atViewPoint: viewPt, imagePoint: imgPt, imgRect: imgRect)
            return
        }

        if vm.activeTool == .step {
            let scaleToImg = CGFloat(vm.imageWidth) / max(imgRect.width, 1)
            let diameter = max(24, vm.activeStrokeWidth * 7.2) * scaleToImg
            vm.commit(.step(imgPt, vm.nextStepNumber, vm.activeColor, diameter))
            return
        }

        dragStartImgPt = imgPt
        dragPointsImg = [imgPt]
        activePreviewItem = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard !ocrActive, let start = dragStartImgPt else { return }
        let viewPt = convert(event.locationInWindow, from: nil)
        let imgRect = currentImageRect
        let clampedViewPt = CGPoint(
            x: min(max(viewPt.x, imgRect.minX), imgRect.maxX),
            y: min(max(viewPt.y, imgRect.minY), imgRect.maxY)
        )
        let imgPt = viewToImagePoint(clampedViewPt, imgRect: imgRect)
        let scaleToImg = CGFloat(vm.imageWidth) / max(imgRect.width, 1)
        let pixelStroke = vm.activeStrokeWidth * scaleToImg

        let shiftHeld = event.modifierFlags.contains(.shift)

        switch vm.activeTool {
        case .rect:
            let rect = CGRect(
                x: min(start.x, imgPt.x),
                y: min(start.y, imgPt.y),
                width: abs(imgPt.x - start.x),
                height: abs(imgPt.y - start.y)
            )
            activePreviewItem = .rect(rect, vm.activeColor, pixelStroke)

        case .ellipse:
            let rect = Self.constrainedRect(from: start, to: imgPt, square: shiftHeld)
            activePreviewItem = .ellipse(rect, vm.activeColor, pixelStroke)

        case .line:
            let end = shiftHeld ? Self.snappedAnglePoint(from: start, to: imgPt) : imgPt
            activePreviewItem = .line(start, end, vm.activeColor, pixelStroke)

        case .arrow:
            activePreviewItem = .arrow(start, imgPt, vm.activeColor, pixelStroke)

        case .pen:
            if let last = dragPointsImg.last, hypot(imgPt.x - last.x, imgPt.y - last.y) >= 1.5 {
                dragPointsImg.append(imgPt)
            }
            activePreviewItem = .pen(dragPointsImg, vm.activeColor, pixelStroke)

        case .highlighter:
            if let last = dragPointsImg.last, hypot(imgPt.x - last.x, imgPt.y - last.y) >= 1.5 {
                dragPointsImg.append(imgPt)
            }
            activePreviewItem = .highlighter(dragPointsImg, vm.activeColor, pixelStroke * 3.8)

        case .mosaic:
            if let last = dragPointsImg.last, hypot(imgPt.x - last.x, imgPt.y - last.y) >= 2.0 {
                dragPointsImg.append(imgPt)
            }
            activePreviewItem = .mosaic(dragPointsImg, pixelStroke * 4.2)

        case .spotlight:
            let rect = CGRect(
                x: min(start.x, imgPt.x),
                y: min(start.y, imgPt.y),
                width: abs(imgPt.x - start.x),
                height: abs(imgPt.y - start.y)
            )
            activePreviewItem = .spotlight(rect)

        case .text, .step:
            break
        }

        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard !ocrActive else { return }
        if let item = activePreviewItem {
            vm.commit(item)
        }
        dragStartImgPt = nil
        dragPointsImg.removeAll()
        activePreviewItem = nil
        needsDisplay = true
    }

    // MARK: - Inline Native Text Input

    private func beginInlineTextInput(
        atViewPoint viewPt: CGPoint,
        imagePoint: CGPoint,
        imgRect: CGRect,
        initialText: String = "",
        color: NSColor? = nil,
        displayFontSize: CGFloat? = nil
    ) {
        cancelInlineTextInput()

        let resolvedColor = color ?? vm.activeColor
        let fontSize = displayFontSize ?? max(14, vm.activeStrokeWidth * 3.6)
        let width = min(280, max(120, imgRect.maxX - viewPt.x - 8))
        let field = NSTextField(frame: NSRect(x: viewPt.x, y: viewPt.y - fontSize * 0.2, width: width, height: fontSize + 12))
        field.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        field.textColor = resolvedColor
        field.backgroundColor = NSColor.black.withAlphaComponent(0.55)
        field.drawsBackground = true
        field.isBordered = true
        field.isBezeled = false
        field.focusRingType = .none
        field.wantsLayer = true
        field.layer?.cornerRadius = 5
        field.layer?.borderWidth = 1.2
        field.layer?.borderColor = resolvedColor.cgColor
        field.placeholderString = textPlaceholder
        field.stringValue = initialText
        field.delegate = self

        addSubview(field)
        inlineTextField = field
        inlineTextImgOrigin = imagePoint
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    private func beginEditingTextAnnotation(
        _ hit: (index: Int, origin: CGPoint, text: String, color: NSColor, fontSize: CGFloat),
        imgRect: CGRect
    ) {
        let scaleFromImg = imgRect.width / max(CGFloat(vm.imageWidth), 1)
        let viewPt = CGPoint(
            x: imgRect.minX + hit.origin.x * scaleFromImg,
            y: imgRect.minY + hit.origin.y * scaleFromImg
        )
        let displayFont = max(12, hit.fontSize * scaleFromImg)
        beginInlineTextInput(
            atViewPoint: viewPt,
            imagePoint: hit.origin,
            imgRect: imgRect,
            initialText: hit.text,
            color: hit.color,
            displayFontSize: displayFont
        )
        editingTextTarget = (hit.index, hit.origin, hit.color, hit.fontSize)
        vm.setEditingHiddenIndex(hit.index)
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
        guard let field = inlineTextField, let origin = inlineTextImgOrigin else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = editingTextTarget
        let imgRect = currentImageRect
        let scaleToImg = CGFloat(vm.imageWidth) / max(imgRect.width, 1)
        let pixelFontSize = max(14, vm.activeStrokeWidth * 3.6) * scaleToImg

        isCancellingInlineText = true
        field.delegate = nil
        field.removeFromSuperview()
        inlineTextField = nil
        inlineTextImgOrigin = nil
        editingTextTarget = nil
        isCancellingInlineText = false
        window?.makeFirstResponder(self)

        if let target {
            vm.setEditingHiddenIndex(nil)
            vm.updateTextAnnotation(at: target.index, newText: text, origin: target.origin, color: target.color, fontSize: target.fontSize)
        } else if !text.isEmpty {
            vm.commit(.text(origin, text, vm.activeColor, pixelFontSize))
        }
    }

    private func cancelInlineTextInput() {
        let hadEditing = editingTextTarget != nil
        isCancellingInlineText = true
        inlineTextField?.delegate = nil
        inlineTextField?.removeFromSuperview()
        inlineTextField = nil
        inlineTextImgOrigin = nil
        editingTextTarget = nil
        isCancellingInlineText = false
        if hadEditing {
            vm.setEditingHiddenIndex(nil)
        }
    }

    private static func constrainedRect(from start: CGPoint, to end: CGPoint, square: Bool) -> CGRect {
        var dx = end.x - start.x
        var dy = end.y - start.y
        if square {
            let side = max(abs(dx), abs(dy))
            dx = dx < 0 ? -side : side
            dy = dy < 0 ? -side : side
        }
        let target = CGPoint(x: start.x + dx, y: start.y + dy)
        return CGRect(
            x: min(start.x, target.x),
            y: min(start.y, target.y),
            width: abs(target.x - start.x),
            height: abs(target.y - start.y)
        )
    }

    private static func snappedAnglePoint(from start: CGPoint, to end: CGPoint) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = hypot(dx, dy)
        guard len > 1 else { return end }
        let angle = atan2(dy, dx)
        let snapped = (angle / (.pi / 4)).rounded() * (.pi / 4)
        return CGPoint(x: start.x + cos(snapped) * len, y: start.y + sin(snapped) * len)
    }

    private func viewToImagePoint(_ pt: CGPoint, imgRect: CGRect) -> CGPoint {
        let nx = (pt.x - imgRect.minX) / max(imgRect.width, 1)
        let ny = (pt.y - imgRect.minY) / max(imgRect.height, 1)
        return CGPoint(
            x: nx * CGFloat(vm.imageWidth),
            y: ny * CGFloat(vm.imageHeight)
        )
    }
}
