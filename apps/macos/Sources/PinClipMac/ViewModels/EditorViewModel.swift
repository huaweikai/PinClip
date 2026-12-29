import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum AnnotationTool: String, CaseIterable, Identifiable {
    case rect
    case ellipse
    case line
    case arrow
    case pen
    case highlighter
    case mosaic
    case text
    case step
    case spotlight

    var id: String { rawValue }
}

enum AnnotationItem {
    case rect(CGRect, NSColor, CGFloat)
    case ellipse(CGRect, NSColor, CGFloat)
    case line(CGPoint, CGPoint, NSColor, CGFloat)
    case arrow(CGPoint, CGPoint, NSColor, CGFloat)
    case pen([CGPoint], NSColor, CGFloat)
    case highlighter([CGPoint], NSColor, CGFloat)
    case mosaic([CGPoint], CGFloat)
    case text(CGPoint, String, NSColor, CGFloat)
    case step(CGPoint, Int, NSColor, CGFloat)
    case spotlight(CGRect)
    case redaction(CGRect, solid: Bool = false)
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
    @Published private(set) var isPrivacyScanning: Bool = false
    @Published private(set) var hasPrivacyMasks: Bool = false
    @Published private(set) var solidPrivacyMasks: Bool = false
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
    private let committedItems = AnnotationHistory()
    private var editingHiddenIndex: Int?
    var commitPendingCanvasEdit: (() -> Void)?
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

    var nextStepNumber: Int {
        committedItems.reduce(0) { acc, item in
            if case .step = item { return acc + 1 }
            return acc
        } + 1
    }

    @discardableResult
    func commit(_ item: AnnotationItem) -> Int {
        committedItems.append(item)
        rebuildOffscreenComposite()
        return committedItems.id(at: committedItems.endIndex - 1)
    }

    func annotation(id: Int) -> AnnotationItem? {
        committedItems.index(forID: id).map { committedItems[$0] }
    }

    func hitAnnotation(at point: CGPoint, tolerance: CGFloat) -> Int? {
        var highlighterID: Int?
        for index in committedItems.indices.reversed() {
            let item = committedItems[index]
            guard AnnotationGeometry.hits(item, at: point, tolerance: tolerance) else { continue }
            let id = committedItems.id(at: index)
            if case .highlighter = item {
                highlighterID = highlighterID ?? id
            } else {
                return id
            }
        }
        return highlighterID
    }

    func beginAnnotationPreview(id: Int) {
        setEditingHiddenIndex(committedItems.index(forID: id))
    }

    func replaceAnnotation(id: Int, with item: AnnotationItem) {
        guard let index = committedItems.index(forID: id) else { return }
        editingHiddenIndex = nil
        committedItems.replace(at: index, with: item)
        rebuildOffscreenComposite()
    }

    func removeAnnotation(id: Int) {
        guard let index = committedItems.index(forID: id) else { return }
        committedItems.remove(at: index)
        rebuildOffscreenComposite()
    }

    func hitTextAnnotation(at imgPt: CGPoint) -> (id: Int, index: Int, origin: CGPoint, text: String, color: NSColor, fontSize: CGFloat)? {
        for index in stride(from: committedItems.count - 1, through: 0, by: -1) {
            if case .text(let origin, let string, let color, let fontSize) = committedItems[index] {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold)
                ]
                let size = (string as NSString).size(withAttributes: attrs)
                let rect = CGRect(x: origin.x, y: origin.y, width: max(12, size.width), height: max(12, size.height))
                    .insetBy(dx: -6, dy: -6)
                if rect.contains(imgPt) {
                    return (committedItems.id(at: index), index, origin, string, color, fontSize)
                }
            }
        }
        return nil
    }

    func updateTextAnnotation(at index: Int, newText: String, color: NSColor) {
        editingHiddenIndex = nil
        if committedItems.indices.contains(index) {
            committedItems.editText(at: index, text: newText, color: color)
        }
        rebuildOffscreenComposite()
    }

    func setEditingHiddenIndex(_ index: Int?) {
        editingHiddenIndex = index
        rebuildOffscreenComposite()
    }

    func undo() {
        commitPendingCanvasEdit?()
        guard committedItems.undo() else { return }
        rebuildOffscreenComposite()
    }

    func redo() {
        commitPendingCanvasEdit?()
        guard committedItems.redo() else { return }
        rebuildOffscreenComposite()
    }

    func resetAnnotations() {
        commitPendingCanvasEdit?()
        editingHiddenIndex = nil
        committedItems.clear()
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
        let imgBounds = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        let visibleItems: [AnnotationItem]
        if let hiddenIdx = editingHiddenIndex, committedItems.indices.contains(hiddenIdx) {
            visibleItems = committedItems.enumerated().compactMap { $0.offset == hiddenIdx ? nil : $0.element }
        } else {
            visibleItems = committedItems.items
        }
        let mosaic = visibleItems.contains(where: {
            if case .mosaic = $0 { return true }
            if case .redaction(_, solid: false) = $0 { return true }
            return false
        }) ? ensureMosaicImage() : nil
        AnnotationRenderer.drawAll(
            visibleItems,
            in: ctx,
            canvasBounds: imgBounds,
            mosaicImage: mosaic,
            mosaicBounds: imgBounds
        )
        ctx.restoreGState()

        committedComposite = ctx.makeImage()
        syncUndoRedoFlags()
    }

    private func syncUndoRedoFlags() {
        canUndo = committedItems.canUndo
        canRedo = committedItems.canRedo
        hasPrivacyMasks = committedItems.items.contains {
            if case .redaction = $0 { return true }
            return false
        }
        canvasRevision &+= 1
    }

    /// Renders a single annotation into a flipped (top-left origin) CoreGraphics context in image-pixel coordinates.
    func drawAnnotation(_ item: AnnotationItem, in ctx: CGContext) {
        let imgBounds = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        let mosaic: CGImage?
        if case .mosaic = item {
            mosaic = ensureMosaicImage()
        } else if case .redaction(_, solid: false) = item {
            mosaic = ensureMosaicImage()
        } else {
            mosaic = nil
        }
        if case .spotlight = item {
            AnnotationRenderer.drawAll([item], in: ctx, canvasBounds: imgBounds, mosaicImage: nil, mosaicBounds: imgBounds)
        } else {
            AnnotationRenderer.draw(item, in: ctx, mosaicImage: mosaic, mosaicBounds: imgBounds)
        }
    }

    // MARK: - One-Click Privacy Redaction

    func toggleSolidPrivacyMasks() {
        solidPrivacyMasks.toggle()
        let solid = solidPrivacyMasks
        committedItems.restyleItems { item in
            if case .redaction(let rect, _) = item {
                return .redaction(rect, solid: solid)
            }
            return item
        }
        rebuildOffscreenComposite()
    }

    func clearPrivacyMasks() {
        commitPendingCanvasEdit?()
        committedItems.forgetAll {
            if case .redaction = $0 { return true }
            return false
        }
        rebuildOffscreenComposite()
    }

    func performPrivacyRedaction(
        locale: ThemeLocaleService,
        includeText: Bool = true,
        includeAvatars: Bool? = nil,
        replaceExisting: Bool = false
    ) {
        commitPendingCanvasEdit?()
        guard !isPrivacyScanning else { return }
        if isOcrActive {
            isOcrActive = false
        }
        // Clicking the button again when masks exist toggles them off (unless an explicit scope menu item was chosen).
        if !replaceExisting && hasPrivacyMasks {
            clearPrivacyMasks()
            let msg = locale.str(L10n.Capture.privacyHidden)
            statusText = msg
            showHud(msg)
            return
        }

        isPrivacyScanning = true
        statusText = locale.str(L10n.Capture.privacyScanning)
        let clientRef = client
        let pngPath = sourcePngPath
        let imgW = CGFloat(imageWidth)
        let imgH = CGFloat(imageHeight)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let regions = try clientRef.detectPrivacyRegions(
                    pngPath,
                    includeText: includeText,
                    includeAvatars: includeAvatars
                )
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isPrivacyScanning = false
                    if replaceExisting {
                        self.committedItems.forgetAll {
                            if case .redaction = $0 { return true }
                            return false
                        }
                    }
                    let imgBounds = CGRect(x: 0, y: 0, width: imgW, height: imgH)
                    var added = 0
                    for region in regions {
                        let raw = CGRect(
                            x: region.x * imgW,
                            y: region.y * imgH,
                            width: max(4, region.width * imgW),
                            height: max(4, region.height * imgH)
                        )
                        let rect = raw.intersection(imgBounds)
                        guard !rect.isNull && rect.width >= 4 && rect.height >= 4 else { continue }
                        let alreadyCovered = self.committedItems.items.contains { item in
                            if case .redaction(let existing, _) = item {
                                return existing.contains(rect)
                            }
                            return false
                        }
                        if !alreadyCovered {
                            self.committedItems.append(.redaction(rect, solid: self.solidPrivacyMasks))
                            added += 1
                        }
                    }
                    self.rebuildOffscreenComposite()
                    if added > 0 {
                        PinMotion.haptic(.levelChange)
                        let msg = "\(locale.str(L10n.Capture.privacyDonePrefix))\(added)\(locale.str(L10n.Capture.privacyDoneSuffix))"
                        self.statusText = msg
                        self.showHud(msg)
                    } else {
                        let msg = locale.str(L10n.Capture.privacyNone)
                        self.statusText = msg
                        self.showHud(msg)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isPrivacyScanning = false
                    let msg = locale.str(L10n.Capture.privacyFailed)
                    self.statusText = msg
                    self.showHud(msg, isError: true)
                }
            }
        }
    }

    // MARK: - OCR & Export Actions

    func toggleOcr() {
        commitPendingCanvasEdit?()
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
        commitPendingCanvasEdit?()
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
