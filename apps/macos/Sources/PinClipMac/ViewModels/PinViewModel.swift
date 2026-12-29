import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PinInitialMode {
    case pin
    case ocr
    case translate
}

enum PinTableExportFormat {
    case tsv
    case markdown
}

struct PinCallbacks {
    let onZoomChanged: (_ zoom: CGFloat) -> Void
    let onBaseSizeChanged: (_ size: NSSize) -> Void
    let onOpacityChanged: (_ alpha: CGFloat) -> Void
    let onClickThroughChanged: (_ enabled: Bool) -> Void
    let onTranslateBarChanged: (_ active: Bool) -> Void
    let onAnnotate: (_ imagePath: String) -> Void
    let onClose: () -> Void
}

final class PinViewModel: ObservableObject {
    private struct TranslationOptions: Equatable {
        let providerId: String?
        let targetLang: String
    }

    @Published private(set) var zoom: CGFloat = 1.0
    @Published private(set) var isSemiTransparent: Bool = false
    @Published private(set) var isClickThrough: Bool = false

    // Silent WeChat-style Live Text state (always active on original image unless translating overlay is shown)
    @Published private(set) var liveTextBlocks: [OcrBlock] = []
    @Published private(set) var isLiveTextAnalyzing: Bool = false
    @Published private(set) var showOcrScanBeam: Bool = false
    @Published private(set) var liveTextTranscript: String?
    @Published private(set) var isOcrSelectMode: Bool = false

    // In-place image translation state
    @Published private(set) var isTranslateActive: Bool = false
    @Published var showTranslatedOverlay: Bool = true
    @Published private(set) var isTranslating: Bool = false
    @Published private var cachedTranslation: (options: TranslationOptions, result: ImageTranslateFileResult)?
    @Published private(set) var translationRevision: Int = 0
    @Published private(set) var plugins: [TranslatorPluginView] = []
    @Published var selectedProviderId: String?
    @Published var targetLang: String = "auto"
    @Published private(set) var detectedSourceLang: String?
    @Published private(set) var translateCopyCounter: Int = 0

    // Feedback & interaction state
    @Published private(set) var toastText: String?
    @Published private(set) var toastIcon: String?
    @Published private(set) var toastIsError: Bool = false
    @Published private(set) var copySuccessCounter: Int = 0
    @Published var isFocused: Bool = true
    @Published var isDragging: Bool = false

    @Published private(set) var image: NSImage
    @Published private(set) var baseImageSize: NSSize
    private(set) var imagePath: String
    let minZoom: CGFloat
    let maxZoom: CGFloat = 3.0
    let initialMode: PinInitialMode
    let liveTextHandle = PinLiveTextHandle()

    private var ownsTempFile: Bool
    private let client: PinClipClient
    private let locale: ThemeLocaleService
    private let callbacks: PinCallbacks
    private lazy var contextMenuTarget = PinContextMenuTarget(vm: self)

    private var liveTextTask: Task<Void, Never>?
    private var isRescanningOcr = false
    private var scanBeamDelayWorkItem: DispatchWorkItem?
    private var toastClearWorkItem: DispatchWorkItem?
    private var autoDimmedForClickThrough = false
    private var translateGeneration: UInt64 = 0

    private var translationOptions: TranslationOptions {
        TranslationOptions(providerId: selectedProviderId, targetLang: targetLang)
    }

    var translationResult: ImageTranslateFileResult? {
        guard let cachedTranslation, cachedTranslation.options == translationOptions else { return nil }
        return cachedTranslation.result
    }

    var isLiveTextInteractive: Bool {
        !isClickThrough && !(isTranslateActive && showTranslatedOverlay)
    }

    var hasActiveTextSelection: Bool {
        isLiveTextInteractive && liveTextHandle.hasActiveTextSelection
    }

    init(
        client: PinClipClient,
        locale: ThemeLocaleService,
        image: NSImage,
        imagePath: String,
        baseImageSize: NSSize,
        minZoom: CGFloat,
        isOwnedTempFile: Bool,
        initialMode: PinInitialMode = .pin,
        callbacks: PinCallbacks
    ) {
        self.client = client
        self.locale = locale
        self.image = image
        self.imagePath = imagePath
        self.baseImageSize = baseImageSize
        self.minZoom = minZoom
        self.ownsTempFile = isOwnedTempFile
        self.initialMode = initialMode
        self.callbacks = callbacks
        self.isOcrSelectMode = (initialMode == .ocr)
        self.isTranslateActive = (initialMode == .translate)
        refreshPlugins()
    }

    deinit {
        liveTextTask?.cancel()
        scanBeamDelayWorkItem?.cancel()
        toastClearWorkItem?.cancel()
        if ownsTempFile {
            try? FileManager.default.removeItem(atPath: imagePath)
        }
    }

    func onAppear() {
        if initialMode == .ocr, isLiveTextInteractive {
            startSilentLiveText()
        }
        if initialMode == .translate {
            runImageTranslation()
        }
    }

    func onDisappear() {
        liveTextTask?.cancel()
        resetLiveTextAnalysis()
        liveTextBlocks = []
        liveTextTranscript = nil
        toastClearWorkItem?.cancel()
        toastClearWorkItem = nil
    }

    // MARK: - Zoom / Opacity / Click-Through

    func adjustZoom(deltaY: CGFloat) {
        let step: CGFloat = deltaY > 0 ? 0.08 : -0.08
        let next = min(max(zoom + step, minZoom), maxZoom)
        guard abs(next - zoom) >= 0.001 else { return }
        zoom = next
        callbacks.onZoomChanged(next)
        showToast("\(Int(round(next * 100)))%")
    }

    func resetZoom() {
        zoom = 1.0
        callbacks.onZoomChanged(1.0)
        showToast("100%")
    }

    func toggleOpacity() {
        autoDimmedForClickThrough = false
        isSemiTransparent.toggle()
        let alpha: CGFloat = isSemiTransparent ? 0.62 : 1.0
        callbacks.onOpacityChanged(alpha)
        showToast(isSemiTransparent ? "62%" : "100%")
    }

    func toggleClickThrough() {
        setClickThrough(!isClickThrough)
    }

    func setClickThrough(_ enabled: Bool) {
        guard isClickThrough != enabled else { return }
        isClickThrough = enabled
        if enabled {
            liveTextHandle.resetSelection()
            if !isSemiTransparent {
                isSemiTransparent = true
                autoDimmedForClickThrough = true
                callbacks.onOpacityChanged(0.62)
            }
        } else if autoDimmedForClickThrough {
            autoDimmedForClickThrough = false
            isSemiTransparent = false
            callbacks.onOpacityChanged(1.0)
        }
        callbacks.onClickThroughChanged(enabled)
        showToast(
            locale.str(enabled ? L10n.Pin.clickThroughOn : L10n.Pin.clickThroughOff),
            icon: PinClipIcons.clickThrough
        )
    }

    // MARK: - Silent WeChat-Style Live Text

    func startSilentLiveText() {
        guard liveTextTask == nil, liveTextTranscript == nil else { return }
        runLiveTextAnalysis(detailed: false)
    }

    func rescanOcr() {
        guard !isClickThrough, !isRescanningOcr else { return }
        showTranslatedOverlay = false
        isOcrSelectMode = true
        runLiveTextAnalysis(detailed: true)
    }

    private func runLiveTextAnalysis(detailed: Bool) {
        let previousTask = liveTextTask
        previousTask?.cancel()
        isRescanningOcr = detailed
        isLiveTextAnalyzing = true

        // In explicit `.ocr` entry mode, only flash the scan beam if analysis takes >140ms
        // so fast OCR results feel instantaneous with zero visual clutter.
        if detailed {
            scanBeamDelayWorkItem?.cancel()
            scanBeamDelayWorkItem = nil
            showOcrScanBeam = true
        } else if initialMode == .ocr {
            let beamWork = DispatchWorkItem { [weak self] in
                guard let self, self.isLiveTextAnalyzing, self.isOcrSelectMode else { return }
                self.showOcrScanBeam = true
            }
            scanBeamDelayWorkItem = beamWork
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: beamWork)
        }

        liveTextTask = Task { @MainActor [weak self, client, imagePath] in
            defer {
                if !Task.isCancelled {
                    self?.resetLiveTextAnalysis()
                }
            }
            if let previousTask { await previousTask.value }
            guard !Task.isCancelled else { return }
            do {
                let blocks = try await withCheckedThrowingContinuation { continuation in
                    Self.startCoreOcr(client: client, path: imagePath, detailed: detailed, continuation: continuation)
                }
                guard !Task.isCancelled, let self else { return }
                if detailed, blocks.isEmpty, self.liveTextTranscript?.isEmpty == false {
                    self.showToast(self.locale.str(L10n.Pin.ocrEmpty), icon: "exclamationmark.circle.fill")
                } else {
                    self.finishLiveTextAnalysis(blocks)
                }
            } catch {
                guard !Task.isCancelled, let self, detailed || self.isOcrSelectMode || self.initialMode == .ocr else { return }
                if !detailed {
                    self.isOcrSelectMode = false
                }
                self.showToast(
                    self.locale.str(L10n.Pin.toastOcrFailed),
                    icon: "exclamationmark.triangle.fill",
                    isError: true
                )
            }
        }
    }

    private static func startCoreOcr(
        client: PinClipClient,
        path: String,
        detailed: Bool,
        continuation: CheckedContinuation<[OcrBlock], Error>
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(with: Result { try client.ocrImageFile(path, detailed: detailed) })
        }
    }

    private func resetLiveTextAnalysis() {
        liveTextTask = nil
        isRescanningOcr = false
        scanBeamDelayWorkItem?.cancel()
        scanBeamDelayWorkItem = nil
        isLiveTextAnalyzing = false
        showOcrScanBeam = false
    }

    private func finishLiveTextAnalysis(_ blocks: [OcrBlock]) {
        liveTextBlocks = blocks
        let transcript = blocks
            .map(\.text)
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        liveTextTranscript = transcript

        if isOcrSelectMode {
            if transcript.isEmpty {
                showToast(locale.str(L10n.Pin.ocrEmpty), icon: "exclamationmark.circle.fill")
            } else {
                showToast(locale.str(L10n.Pin.ocrReady), icon: "checkmark.circle.fill")
            }
        }
    }

    /// Toggles dedicated text-selection mode on the image (never overwrites the clipboard).
    func toggleOcrSelectMode() {
        if isOcrSelectMode {
            isOcrSelectMode = false
            showOcrScanBeam = false
            liveTextHandle.resetSelection()
            return
        }
        if isTranslateActive && showTranslatedOverlay {
            showTranslatedOverlay = false
        }
        isOcrSelectMode = true
        if let transcript = liveTextTranscript {
            if transcript.isEmpty {
                showToast(locale.str(L10n.Pin.ocrEmpty), icon: "exclamationmark.circle.fill")
            } else {
                showToast(locale.str(L10n.Pin.ocrReady), icon: "checkmark.circle.fill")
            }
            return
        }
        showOcrScanBeam = true
        if !isLiveTextAnalyzing {
            startSilentLiveText()
        }
    }

    /// Copies only the currently selected text on the image (triggered by ⌘C when text is selected).
    @discardableResult
    func copySelectedText() -> Bool {
        liveTextHandle.copySelectedText()
    }

    // MARK: - In-Place Image Translation

    func refreshPlugins() {
        let enabled = (try? client.listPlugins().filter { $0.enabled }) ?? []
        plugins = enabled
        if let current = selectedProviderId, enabled.contains(where: { $0.id == current }) {
            return
        }
        selectedProviderId = enabled.first(where: { $0.is_default })?.id ?? enabled.first?.id
    }

    func toggleTranslate() {
        if isTranslateActive {
            closeTranslate()
        } else {
            openTranslate()
        }
    }

    func openTranslate() {
        refreshPlugins()
        if !isTranslateActive {
            isTranslateActive = true
            showTranslatedOverlay = true
            callbacks.onTranslateBarChanged(true)
        } else {
            showTranslatedOverlay = true
        }
        if translationResult == nil && !isTranslating {
            handleProviderOrLanguageChanged()
        }
    }

    func closeTranslate() {
        guard isTranslateActive else { return }
        translateGeneration &+= 1
        isTranslateActive = false
        isTranslating = false
        callbacks.onTranslateBarChanged(false)
    }

    func handleProviderOrLanguageChanged() {
        guard isTranslateActive else { return }
        if let existing = cachedTranslation?.result, !existing.blocks.isEmpty {
            retranslateExistingBlocks(existing)
        } else {
            runImageTranslation()
        }
    }

    func runImageTranslation() {
        translateGeneration &+= 1
        let gen = translateGeneration
        isTranslating = true
        let options = translationOptions
        let clientRef = client
        let path = imagePath

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let res = try clientRef.translateImageFile(path, providerId: options.providerId, targetLang: options.targetLang)
                DispatchQueue.main.async {
                    guard let self, self.translateGeneration == gen else { return }
                    self.isTranslating = false
                    self.cachedTranslation = (options, res)
                    self.detectedSourceLang = res.detected_source_lang
                    self.translationRevision &+= 1
                    if res.blocks.isEmpty {
                        self.showToast(self.locale.str(L10n.Pin.ocrEmpty), icon: "exclamationmark.circle.fill")
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.translateGeneration == gen else { return }
                    self.isTranslating = false
                    self.showToast(error.localizedDescription, icon: "exclamationmark.triangle.fill", isError: true)
                }
            }
        }
    }

    private func retranslateExistingBlocks(_ existing: ImageTranslateFileResult) {
        translateGeneration &+= 1
        let gen = translateGeneration
        isTranslating = true
        let options = translationOptions
        let clientRef = client

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let res = try clientRef.retranslateBlocks(existing.blocks, providerId: options.providerId, targetLang: options.targetLang)
                DispatchQueue.main.async {
                    guard let self, self.translateGeneration == gen else { return }
                    self.isTranslating = false
                    let result = ImageTranslateFileResult(
                        png_path: existing.png_path,
                        image_width: existing.image_width,
                        image_height: existing.image_height,
                        provider_id: res.provider_id,
                        detected_source_lang: res.detected_source_lang,
                        resolved_target_lang: res.resolved_target_lang,
                        fallback_from: res.fallback_from,
                        blocks: res.blocks
                    )
                    self.cachedTranslation = (options, result)
                    self.detectedSourceLang = res.detected_source_lang
                    self.translationRevision &+= 1
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.translateGeneration == gen else { return }
                    self.isTranslating = false
                    self.showToast(error.localizedDescription, icon: "exclamationmark.triangle.fill", isError: true)
                }
            }
        }
    }

    func copyAllTranslatedText() {
        guard let blocks = translationResult?.blocks, !blocks.isEmpty else { return }
        let joined = blocks.map(\.translated).joined(separator: "\n")
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(joined, forType: .string)
        PinMotion.haptic(.generic)
        translateCopyCounter &+= 1
        showToast(locale.str(L10n.Translate.copiedTrans), icon: "checkmark.circle.fill")
    }

    func notifyCopiedSnippet() {
        showToast(locale.str(L10n.Pin.toastCopied), icon: "checkmark.circle.fill")
    }

    // MARK: - Image Actions

    func copyImage() {
        do {
            try client.copyImageFileToClipboard(imagePath)
            copySuccessCounter &+= 1
            showToast(locale.str(L10n.Pin.toastCopied), icon: "checkmark.circle.fill")
        } catch {
            showToast(locale.str(L10n.Pin.toastCopyFailed), icon: "exclamationmark.triangle.fill", isError: true)
        }
    }

    func saveToDesktop() {
        do {
            _ = try client.saveImageFileToDesktop(imagePath)
            PinMotion.haptic(.generic)
            showToast(locale.str(L10n.Pin.toastSaved), icon: "checkmark.circle.fill")
        } catch {
            showToast(locale.str(L10n.Pin.toastSaveFailed), icon: "exclamationmark.triangle.fill", isError: true)
        }
    }

    func copyAsTable(_ format: PinTableExportFormat) {
        let clientRef = client
        let cachedBlocks = liveTextBlocks
        let path = imagePath
        let label = format == .tsv ? "TSV" : "Markdown"

        if !cachedBlocks.isEmpty {
            do {
                let table = try clientRef.ocrBlocksToTable(cachedBlocks)
                finishCopyTable(table, format: format, label: label)
            } catch {
                showToast(locale.str(L10n.Pin.toastOcrFailed), icon: "exclamationmark.triangle.fill", isError: true)
            }
            return
        }

        showOcrScanBeam = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let table = try clientRef.ocrTableFromImageFile(path)
                DispatchQueue.main.async {
                    guard let self, self.imagePath == path else { return }
                    self.showOcrScanBeam = false
                    self.finishCopyTable(table, format: format, label: label)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.imagePath == path else { return }
                    self.showOcrScanBeam = false
                    self.showToast(self.locale.str(L10n.Pin.toastOcrFailed), icon: "exclamationmark.triangle.fill", isError: true)
                }
            }
        }
    }

    private func finishCopyTable(_ table: OcrTableResult, format: PinTableExportFormat, label: String) {
        let output = format == .tsv ? table.tsv : table.markdown
        guard table.rows > 0, !output.isEmpty else {
            showToast(locale.str(L10n.Pin.tableEmpty), icon: "exclamationmark.circle.fill")
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(output, forType: .string)
        PinMotion.haptic(.generic)
        showToast(
            "\(locale.str(L10n.Pin.tableCopiedPrefix))\(table.rows)×\(table.cols) (\(label))",
            icon: "checkmark.circle.fill"
        )
    }

    func openAnnotateEditor() {
        callbacks.onAnnotate(imagePath)
    }

    func rotateClockwise90() {
        applyImageTransform(rotate90CW: true)
    }

    func flipHorizontal() {
        applyImageTransform(rotate90CW: false)
    }

    private func applyImageTransform(rotate90CW: Bool) {
        guard let srcCG = loadCurrentCGImage() else { return }
        let srcW = srcCG.width
        let srcH = srcCG.height
        guard srcW > 0, srcH > 0 else { return }

        let dstW = rotate90CW ? srcH : srcW
        let dstH = rotate90CW ? srcW : srcH
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        if rotate90CW {
            // Rotate 90° clockwise in CG bottom-left coordinate space
            ctx.translateBy(x: 0, y: CGFloat(dstH))
            ctx.rotate(by: -.pi / 2)
            ctx.draw(srcCG, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
        } else {
            // Mirror horizontally
            ctx.translateBy(x: CGFloat(dstW), y: 0)
            ctx.scaleBy(x: -1, y: 1)
            ctx.draw(srcCG, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
        }

        guard let outCG = ctx.makeImage() else { return }

        let nextPath = NSTemporaryDirectory()
            + "pinclip_pin_xf_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(6)).png"
        guard Self.writePNG(outCG, to: nextPath) else { return }

        let oldPath = imagePath
        let oldOwned = ownsTempFile
        imagePath = nextPath
        ownsTempFile = true
        if oldOwned {
            try? FileManager.default.removeItem(atPath: oldPath)
        }

        let nextSize = rotate90CW
            ? NSSize(width: baseImageSize.height, height: baseImageSize.width)
            : baseImageSize
        let nextNSImage = NSImage(cgImage: outCG, size: nextSize)
        image = nextNSImage
        if rotate90CW {
            baseImageSize = nextSize
            callbacks.onBaseSizeChanged(nextSize)
        }

        // Invalidate cached OCR & translation since image geometry changed
        liveTextTask?.cancel()
        resetLiveTextAnalysis()
        liveTextBlocks = []
        liveTextTranscript = nil
        liveTextHandle.resetSelection()
        cachedTranslation = nil
        if isOcrSelectMode && isLiveTextInteractive {
            startSilentLiveText()
        }
        if isTranslateActive {
            handleProviderOrLanguageChanged()
        }

        PinMotion.haptic(.generic)
        showToast(
            locale.str(rotate90CW ? L10n.Pin.toastRotated : L10n.Pin.toastFlipped),
            icon: "checkmark.circle.fill"
        )
    }

    private func loadCurrentCGImage() -> CGImage? {
        let url = URL(fileURLWithPath: imagePath)
        if let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            return cg
        }
        var rect = NSRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    private static func writePNG(_ cgImage: CGImage, to path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        return CGImageDestinationFinalize(dest)
    }

    func appendContextMenuItems(to menu: NSMenu) {
        guard !isClickThrough else { return }
        let target = contextMenuTarget

        func addItem(_ title: L10nText, action: Selector) {
            let item = NSMenuItem(title: locale.str(title), action: action, keyEquivalent: "")
            item.target = target
            menu.addItem(item)
        }

        addItem(L10n.Pin.copyTableTsv, action: #selector(PinContextMenuTarget.copyTableTsv))
        addItem(L10n.Pin.copyTableMd, action: #selector(PinContextMenuTarget.copyTableMd))
        addItem(L10n.Pin.ocrRescan, action: #selector(PinContextMenuTarget.rescanOcr))
        menu.addItem(.separator())
        addItem(L10n.Pin.rotate, action: #selector(PinContextMenuTarget.rotateCW))
        addItem(L10n.Pin.flipH, action: #selector(PinContextMenuTarget.flipH))
        addItem(L10n.Pin.annotate, action: #selector(PinContextMenuTarget.annotate))
        menu.addItem(.separator())
        addItem(L10n.Pin.copy, action: #selector(PinContextMenuTarget.copyImage))
        addItem(L10n.Pin.save, action: #selector(PinContextMenuTarget.saveImage))
        menu.addItem(.separator())
        addItem(L10n.Pin.close, action: #selector(PinContextMenuTarget.closePin))
    }

    func close() {
        callbacks.onClose()
    }

    private func showToast(_ text: String, icon: String? = nil, isError: Bool = false) {
        toastClearWorkItem?.cancel()
        toastText = text
        toastIcon = icon
        toastIsError = isError
        let work = DispatchWorkItem { [weak self] in
            self?.toastText = nil
            self?.toastIcon = nil
            self?.toastIsError = false
        }
        toastClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (isError ? 2.4 : 1.5), execute: work)
    }
}

private final class PinContextMenuTarget: NSObject {
    weak var vm: PinViewModel?

    init(vm: PinViewModel) {
        self.vm = vm
    }

    @objc func copyTableTsv() { vm?.copyAsTable(.tsv) }
    @objc func copyTableMd() { vm?.copyAsTable(.markdown) }
    @objc func rescanOcr() { vm?.rescanOcr() }
    @objc func rotateCW() { vm?.rotateClockwise90() }
    @objc func flipH() { vm?.flipHorizontal() }
    @objc func annotate() { vm?.openAnnotateEditor() }
    @objc func copyImage() { vm?.copyImage() }
    @objc func saveImage() { vm?.saveToDesktop() }
    @objc func closePin() { vm?.close() }
}
