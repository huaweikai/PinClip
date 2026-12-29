import AppKit
import Carbon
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
    private struct AnnotationDrag {
        let id: Int
        let original: AnnotationItem
        let bounds: CGRect
        let anchor: CGPoint
        let handle: AnnotationResizeHandle?
    }

    private let vm: EditorViewModel
    var textPlaceholder: String
    private var lastRevision: Int = -1
    private var ocrActive: Bool = false

    private var dragStartImgPt: CGPoint?
    private var dragPointsImg: [CGPoint] = []
    private var activePreviewItem: AnnotationItem?
    private var selectedAnnotationID: Int?
    private var annotationDrag: AnnotationDrag?
    private var transformedPreview: AnnotationItem?

    private weak var inlineTextField: NSTextField?
    private var inlineTextImgOrigin: CGPoint?
    private var editingTextTarget: (index: Int, color: NSColor)?
    private var isCancellingInlineText: Bool = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(viewModel: EditorViewModel, textPlaceholder: String) {
        self.vm = viewModel
        self.textPlaceholder = textPlaceholder
        super.init(frame: .zero)
        wantsLayer = true
        vm.commitPendingCanvasEdit = { [weak self] in
            self?.finishAnnotationDrag(commit: true)
            self?.finishDrawing()
            self?.commitInlineTextIfNeeded()
        }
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
        if let active = transformedPreview ?? activePreviewItem {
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

        if !ocrActive, let selected = selectedAnnotationInView(imgRect: imgRect), editingTextTarget == nil {
            drawSelection(selected, in: ctx)
        }
    }

    // MARK: - Pointer Handling

    override func mouseDown(with event: NSEvent) {
        guard !ocrActive else { return }
        commitInlineTextIfNeeded()

        let viewPt = convert(event.locationInWindow, from: nil)
        let imgRect = currentImageRect
        guard imgRect.contains(viewPt) else { return }

        window?.makeFirstResponder(self)
        let imgPt = viewToImagePoint(viewPt, imgRect: imgRect)
        let textHit = vm.hitTextAnnotation(at: imgPt)

        if event.clickCount == 2, let hit = textHit {
            selectedAnnotationID = hit.id
            beginEditingTextAnnotation(hit, imgRect: imgRect)
            return
        }

        if let id = selectedAnnotationID, let bounds = selectedAnnotationInView(imgRect: imgRect) {
            if let handle = AnnotationGeometry.hitHandle(at: viewPt, in: bounds, radius: DesignTokens.Space.s2) {
                beginAnnotationDrag(id: id, anchor: imgPt, handle: handle)
                return
            }
            if textHit == nil && bounds.contains(viewPt) {
                beginAnnotationDrag(id: id, anchor: imgPt, handle: nil)
                return
            }
        }

        let tolerance = DesignTokens.Space.s1 * CGFloat(vm.imageWidth) / imgRect.width
        if let id = textHit?.id ?? vm.hitAnnotation(at: imgPt, tolerance: tolerance) {
            beginAnnotationDrag(id: id, anchor: imgPt, handle: nil)
            return
        }
        selectedAnnotationID = nil
        needsDisplay = true

        if vm.activeTool == .text {
            beginInlineTextInput(atViewPoint: viewPt, imagePoint: imgPt, imgRect: imgRect)
            return
        }

        if vm.activeTool == .step {
            let scaleToImg = CGFloat(vm.imageWidth) / max(imgRect.width, 1)
            let diameter = max(24, vm.activeStrokeWidth * 7.2) * scaleToImg
            selectedAnnotationID = vm.commit(.step(imgPt, vm.nextStepNumber, vm.activeColor, diameter))
            return
        }

        dragStartImgPt = imgPt
        dragPointsImg = [imgPt]
        activePreviewItem = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard !ocrActive else { return }
        let viewPt = convert(event.locationInWindow, from: nil)
        let imgRect = currentImageRect
        let scaleToImg = CGFloat(vm.imageWidth) / max(imgRect.width, 1)
        if annotationDrag != nil {
            updateAnnotationDrag(to: viewToImagePoint(viewPt, imgRect: imgRect), scaleToImg: scaleToImg)
            return
        }
        guard let start = dragStartImgPt else { return }
        let clampedViewPt = CGPoint(
            x: min(max(viewPt.x, imgRect.minX), imgRect.maxX),
            y: min(max(viewPt.y, imgRect.minY), imgRect.maxY)
        )
        let imgPt = viewToImagePoint(clampedViewPt, imgRect: imgRect)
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
            let rect = AnnotationGeometry.constrainedEllipseRect(from: start, to: imgPt, in: imageBounds, circle: shiftHeld)
            activePreviewItem = .ellipse(rect, vm.activeColor, pixelStroke)

        case .line:
            let end = shiftHeld
                ? AnnotationGeometry.snappedLineEnd(from: start, to: viewToImagePoint(viewPt, imgRect: imgRect), in: imageBounds)
                : imgPt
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
        finishAnnotationDrag(commit: true)
        finishDrawing()
    }

    private func finishDrawing() {
        guard dragStartImgPt != nil else { return }
        if let item = activePreviewItem {
            selectedAnnotationID = vm.commit(item)
        }
        dragStartImgPt = nil
        dragPointsImg.removeAll()
        activePreviewItem = nil
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard !ocrActive, inlineTextField == nil, let id = selectedAnnotationID,
              let item = vm.annotation(id: id), modifiers.subtracting(.shift).isEmpty else {
            super.keyDown(with: event)
            return
        }

        let step = (modifiers.contains(.shift) ? 10.0 : 1.0) * CGFloat(vm.imageWidth) / max(currentImageRect.width, 1)
        let offset: CGPoint
        switch Int(event.keyCode) {
        case kVK_Escape:
            finishAnnotationDrag(commit: false)
            selectedAnnotationID = nil
            needsDisplay = true
            return
        case kVK_Delete, kVK_ForwardDelete:
            finishAnnotationDrag(commit: false)
            vm.removeAnnotation(id: id)
            selectedAnnotationID = nil
            needsDisplay = true
            return
        case kVK_LeftArrow: offset = CGPoint(x: -step, y: 0)
        case kVK_RightArrow: offset = CGPoint(x: step, y: 0)
        case kVK_UpArrow: offset = CGPoint(x: 0, y: -step)
        case kVK_DownArrow: offset = CGPoint(x: 0, y: step)
        default:
            super.keyDown(with: event)
            return
        }
        finishAnnotationDrag(commit: false)
        let source = AnnotationGeometry.annotationBounds(for: item)
        let target = AnnotationGeometry.moveBounds(source, by: offset, in: imageBounds)
        if source != target {
            vm.replaceAnnotation(id: id, with: AnnotationGeometry.transformedAnnotation(item, from: source, to: target, limit: imageBounds))
        }
    }

    private var imageBounds: CGRect {
        CGRect(x: 0, y: 0, width: vm.imageWidth, height: vm.imageHeight)
    }

    private func selectedAnnotationInView(imgRect: CGRect) -> CGRect? {
        guard let id = selectedAnnotationID, let item = transformedPreview ?? vm.annotation(id: id) else { return nil }
        let scale = imgRect.width / CGFloat(vm.imageWidth)
        let bounds = AnnotationGeometry.annotationBounds(for: item)
        return CGRect(
            x: imgRect.minX + bounds.minX * scale, y: imgRect.minY + bounds.minY * scale,
            width: bounds.width * scale, height: bounds.height * scale
        )
    }

    private func drawSelection(_ rect: CGRect, in ctx: CGContext) {
        let accent = DesignTokens.Theme.Capture.active.dark.cgColor
        let radius = DesignTokens.Space.s1
        ctx.saveGState()
        ctx.setStrokeColor(accent)
        ctx.setLineDash(phase: 0, lengths: [DesignTokens.Space.s1, DesignTokens.Space.s1])
        ctx.stroke(rect.insetBy(dx: -radius, dy: -radius))
        ctx.setLineDash(phase: 0, lengths: [])
        ctx.setFillColor(DesignTokens.Theme.Text.onAccent.dark.cgColor)
        for handle in AnnotationResizeHandle.allCases {
            let center = AnnotationGeometry.handlePoint(for: handle, in: rect)
            let dot = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            ctx.fillEllipse(in: dot)
            ctx.strokeEllipse(in: dot)
        }
        ctx.restoreGState()
    }

    private func beginAnnotationDrag(id: Int, anchor: CGPoint, handle: AnnotationResizeHandle?) {
        guard let item = vm.annotation(id: id) else { return }
        selectedAnnotationID = id
        annotationDrag = AnnotationDrag(
            id: id, original: item, bounds: AnnotationGeometry.annotationBounds(for: item), anchor: anchor, handle: handle
        )
        needsDisplay = true
    }

    private func updateAnnotationDrag(to point: CGPoint, scaleToImg: CGFloat) {
        guard let drag = annotationDrag else { return }
        let delta = CGPoint(x: point.x - drag.anchor.x, y: point.y - drag.anchor.y)
        if transformedPreview == nil && hypot(delta.x, delta.y) < DesignTokens.Space.s1 * scaleToImg { return }
        let target: CGRect
        if let handle = drag.handle {
            target = AnnotationGeometry.applyAnnotationResize(
                initial: drag.bounds, handle: handle, delta: delta, limit: imageBounds,
                minimumSize: DesignTokens.Space.s4 * scaleToImg
            )
        } else {
            target = AnnotationGeometry.moveBounds(drag.bounds, by: delta, in: imageBounds)
        }
        if target == drag.bounds || delta == .zero {
            if transformedPreview != nil {
                transformedPreview = nil
                vm.setEditingHiddenIndex(nil)
                needsDisplay = true
            }
            return
        }
        if transformedPreview == nil { vm.beginAnnotationPreview(id: drag.id) }
        transformedPreview = AnnotationGeometry.transformedAnnotation(drag.original, from: drag.bounds, to: target, limit: imageBounds)
        needsDisplay = true
    }

    private func finishAnnotationDrag(commit: Bool) {
        guard let drag = annotationDrag else { return }
        let preview = transformedPreview
        annotationDrag = nil
        transformedPreview = nil
        if let preview {
            if commit { vm.replaceAnnotation(id: drag.id, with: preview) }
            else { vm.setEditingHiddenIndex(nil) }
        }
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
        _ hit: (id: Int, index: Int, origin: CGPoint, text: String, color: NSColor, fontSize: CGFloat),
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
        editingTextTarget = (hit.index, hit.color)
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
            vm.updateTextAnnotation(at: target.index, newText: text, color: target.color)
        } else if !text.isEmpty {
            selectedAnnotationID = vm.commit(.text(origin, text, vm.activeColor, pixelFontSize))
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

    private func viewToImagePoint(_ pt: CGPoint, imgRect: CGRect) -> CGPoint {
        let nx = (pt.x - imgRect.minX) / max(imgRect.width, 1)
        let ny = (pt.y - imgRect.minY) / max(imgRect.height, 1)
        return CGPoint(
            x: nx * CGFloat(vm.imageWidth),
            y: ny * CGFloat(vm.imageHeight)
        )
    }
}
