import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum AnnotationTool: String, CaseIterable, Identifiable {
    case rect
    case arrow
    case pen
    case mosaic
    case text

    var id: String { rawValue }
}

enum AnnotationItem {
    case rect(CGRect, NSColor, CGFloat)
    case arrow(CGPoint, CGPoint, NSColor, CGFloat)
    case pen([CGPoint], NSColor, CGFloat)
    case mosaic([CGPoint], CGFloat)
    case text(CGPoint, String, NSColor, CGFloat)
}

struct EditorCallbacks {
    let onPin: (_ pngPath: String, _ isOwnedTempFile: Bool) -> Void
    let onTranslate: (_ pngPath: String, _ isOwnedTempFile: Bool) -> Void
    let onClose: () -> Void
}

final class EditorViewModel: ObservableObject {
    static var palette: [NSColor] { DesignTokens.annotationPalette }
    static var strokePresets: [(label: String, width: CGFloat)] { DesignTokens.strokePresets }

    @Published var activeTool: AnnotationTool = .rect
    @Published var activeColorIndex: Int = 0
    @Published var strokePresetIndex: Int = 1
    @Published private(set) var canUndo: Bool = false
    @Published private(set) var canRedo: Bool = false
    @Published private(set) var canvasRevision: Int = 0

    @Published private(set) var isOcrActive: Bool = false
    @Published private(set) var isOcrLoading: Bool = false
    @Published private(set) var ocrBlocks: [OcrBlock] = []
    @Published private(set) var statusText: String = ""
    @Published private(set) var hudText: String?
    @Published private(set) var hudIsError: Bool = false
    @Published private(set) var copySuccessCounter: Int = 0

    let sourcePngPath: String
    let baseCGImage: CGImage
    let imageWidth: Int
    let imageHeight: Int

    private(set) var committedComposite: CGImage?
    private var mosaicCGImage: CGImage?
    private var committedItems: [AnnotationItem] = []
    private var redoStack: [AnnotationItem] = []
    private var cachedOcrBlocks: [OcrBlock]?
    private let ownsSourceTempFile: Bool
    private let client: PinClipClient
    private let callbacks: EditorCallbacks
    private var hudClearWorkItem: DispatchWorkItem?

    var activeColor: NSColor {
        Self.palette[min(max(activeColorIndex, 0), Self.palette.count - 1)]
    }

    var activeStrokeWidth: CGFloat {
        Self.strokePresets[min(max(strokePresetIndex, 0), Self.strokePresets.count - 1)].width
    }

    var displayCGImage: CGImage {
        committedComposite ?? baseCGImage
    }

    init?(
        client: PinClipClient,
        pngPath: String,
        isOwnedTempFile: Bool,
        callbacks: EditorCallbacks
    ) {
        let url = URL(fileURLWithPath: pngPath)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }

        self.client = client
        self.sourcePngPath = pngPath
        self.ownsSourceTempFile = isOwnedTempFile
        self.callbacks = callbacks
        self.baseCGImage = cg
        self.imageWidth = cg.width
        self.imageHeight = cg.height
        self.statusText = "\(cg.width) × \(cg.height) px"
    }

    deinit {
        hudClearWorkItem?.cancel()
        if ownsSourceTempFile {
            try? FileManager.default.removeItem(atPath: sourcePngPath)
        }
    }

    func showHud(_ text: String, isError: Bool = false) {
        hudClearWorkItem?.cancel()
        hudText = text
        hudIsError = isError
        let work = DispatchWorkItem { [weak self] in
            self?.hudText = nil
            self?.hudIsError = false
        }
        hudClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    // MARK: - Annotation History & Offscreen Compositing

    func commit(_ item: AnnotationItem) {
        committedItems.append(item)
        redoStack.removeAll()
        rebuildOffscreenComposite()
    }

    func undo() {
        guard let last = committedItems.popLast() else { return }
        redoStack.append(last)
        rebuildOffscreenComposite()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        committedItems.append(next)
        rebuildOffscreenComposite()
    }

    func resetAnnotations() {
        guard !committedItems.isEmpty else { return }
        committedItems.removeAll()
        redoStack.removeAll()
        committedComposite = nil
        syncUndoRedoFlags()
    }

    func ensureMosaicImage() -> CGImage? {
        if let existing = mosaicCGImage {
            return existing
        }
        let blockScale = max(12.0, min(Double(imageWidth), Double(imageHeight)) / 55.0)
        guard let cg = AnnotationRenderer.makeMosaicImage(from: baseCGImage, blockScale: blockScale) else {
            return nil
        }
        mosaicCGImage = cg
        return cg
    }

    private func rebuildOffscreenComposite() {
        if committedItems.isEmpty {
            committedComposite = nil
            syncUndoRedoFlags()
            return
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: imageWidth,
            height: imageHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        // Draw base image in standard CG bottom-left coordinates
        ctx.draw(baseCGImage, in: CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))

        // Flip into top-left image-pixel space for vector annotations
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(imageHeight))
        ctx.scaleBy(x: 1, y: -1)
        for item in committedItems {
            drawAnnotation(item, in: ctx)
        }
        ctx.restoreGState()

        committedComposite = ctx.makeImage()
        syncUndoRedoFlags()
    }

    private func syncUndoRedoFlags() {
        canUndo = !committedItems.isEmpty
        canRedo = !redoStack.isEmpty
        canvasRevision &+= 1
    }

    /// Renders a single annotation into a flipped (top-left origin) CoreGraphics context in image-pixel coordinates.
    func drawAnnotation(_ item: AnnotationItem, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch item {
        case .rect(let rect, let color, let lineWidth):
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.stroke(rect.standardized)

        case .arrow(let start, let end, let color, let lineWidth):
            let dx = end.x - start.x
            let dy = end.y - start.y
            let length = hypot(dx, dy)
            guard length > 2 else { break }

            let headLen = max(lineWidth * 4.2, 16)
            let headAngle: CGFloat = .pi / 6.5
            let angle = atan2(dy, dx)
            let shaftEnd = CGPoint(
                x: end.x - cos(angle) * (headLen * 0.72),
                y: end.y - sin(angle) * (headLen * 0.72)
            )

            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.move(to: start)
            ctx.addLine(to: shaftEnd)
            ctx.strokePath()

            let p1 = CGPoint(
                x: end.x - headLen * cos(angle - headAngle),
                y: end.y - headLen * sin(angle - headAngle)
            )
            let p2 = CGPoint(
                x: end.x - headLen * cos(angle + headAngle),
                y: end.y - headLen * sin(angle + headAngle)
            )
            ctx.setFillColor(color.cgColor)
            ctx.beginPath()
            ctx.move(to: end)
            ctx.addLine(to: p1)
            ctx.addLine(to: p2)
            ctx.closePath()
            ctx.fillPath()

        case .pen(let points, let color, let lineWidth):
            guard points.count >= 2 else { break }
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.move(to: points[0])
            for pt in points.dropFirst() {
                ctx.addLine(to: pt)
            }
            ctx.strokePath()

        case .mosaic(let points, let brushWidth):
            guard points.count >= 2, let mosaicImg = ensureMosaicImage() else { break }
            let path = CGMutablePath()
            path.move(to: points[0])
            for pt in points.dropFirst() {
                path.addLine(to: pt)
            }
            let stroked = path.copy(
                strokingWithWidth: brushWidth,
                lineCap: .round,
                lineJoin: .round,
                miterLimit: 4
            )
            ctx.addPath(stroked)
            ctx.clip()
            // Flip back and draw tiny mosaic image with nearest-neighbor scaling for crisp pixel blocks
            ctx.interpolationQuality = .none
            ctx.translateBy(x: 0, y: CGFloat(imageHeight))
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(mosaicImg, in: CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))

        case .text(let origin, let string, let color, let fontSize):
            guard !string.isEmpty else { break }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: color,
                .strokeColor: NSColor.black.withAlphaComponent(0.55),
                .strokeWidth: -2.0
            ]
            NSGraphicsContext.saveGraphicsState()
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.current = nsCtx
            (string as NSString).draw(at: origin, withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
        }

        ctx.restoreGState()
    }

    // MARK: - OCR & Export Actions

    func toggleOcr() {
        if isOcrActive {
            isOcrActive = false
            return
        }
        if let cached = cachedOcrBlocks {
            ocrBlocks = cached
            isOcrActive = true
            statusText = "OCR: \(cached.count) blocks"
            return
        }
        guard !isOcrLoading else { return }
        isOcrLoading = true
        statusText = "Apple Vision OCR 识别中..."
        let clientRef = client
        let pngPath = sourcePngPath

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let blocks = try clientRef.ocrImageFile(pngPath)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isOcrLoading = false
                    self.cachedOcrBlocks = blocks
                    self.ocrBlocks = blocks
                    self.isOcrActive = true
                    self.statusText = "OCR 识别完成（\(blocks.count) 处文本，可直接划选复制）"
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isOcrLoading = false
                    self.statusText = "OCR 失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func copyAndClose() {
        guard let exported = exportFlattenedTempPNG() else {
            statusText = "Export failed"
            showHud("Export failed", isError: true)
            return
        }
        do {
            try client.copyImageFileToClipboard(exported.path)
            if exported.isTemp {
                try? FileManager.default.removeItem(atPath: exported.path)
            }
            copySuccessCounter &+= 1
            if PinMotion.isOff {
                callbacks.onClose()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { [weak self] in
                    self?.callbacks.onClose()
                }
            }
        } catch {
            if exported.isTemp {
                try? FileManager.default.removeItem(atPath: exported.path)
            }
            statusText = error.localizedDescription
            showHud(error.localizedDescription, isError: true)
        }
    }

    func saveToDesktop() {
        guard let exported = exportFlattenedTempPNG() else {
            statusText = "Export failed"
            showHud("Export failed", isError: true)
            return
        }
        defer {
            if exported.isTemp {
                try? FileManager.default.removeItem(atPath: exported.path)
            }
        }
        do {
            let savedPath = try client.saveImageFileToDesktop(exported.path)
            let name = URL(fileURLWithPath: savedPath).lastPathComponent
            statusText = name
            PinMotion.haptic(.generic)
            showHud(name)
        } catch {
            statusText = error.localizedDescription
            showHud(error.localizedDescription, isError: true)
        }
    }

    func sendToPin() {
        guard let exported = exportFlattenedTempPNG(alwaysCreateFreshCopy: true) else {
            statusText = "导出图片失败"
            return
        }
        callbacks.onPin(exported.path, true)
        callbacks.onClose()
    }

    func sendToTranslate() {
        guard let exported = exportFlattenedTempPNG(alwaysCreateFreshCopy: true) else {
            statusText = "导出图片失败"
            return
        }
        callbacks.onTranslate(exported.path, true)
        callbacks.onClose()
    }

    private func exportFlattenedTempPNG(alwaysCreateFreshCopy: Bool = false) -> (path: String, isTemp: Bool)? {
        if committedItems.isEmpty && !alwaysCreateFreshCopy {
            return (sourcePngPath, false)
        }

        let targetURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("pinclip_edit_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(6)).png")

        if committedItems.isEmpty {
            do {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: sourcePngPath), to: targetURL)
                return (targetURL.path, true)
            } catch {
                return nil
            }
        }

        guard let dest = CGImageDestinationCreateWithURL(targetURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, displayCGImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return (targetURL.path, true)
    }
}
