import AppKit
import Foundation
import VisionKit

enum PinInitialMode {
    case pin
    case ocr
    case translate
}

struct PinCallbacks {
    let onZoomChanged: (_ zoom: CGFloat) -> Void
    let onOpacityChanged: (_ alpha: CGFloat) -> Void
    let onClickThroughChanged: (_ enabled: Bool) -> Void
    let onTranslateBarChanged: (_ active: Bool) -> Void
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
    @Published private(set) var liveTextAnalysis: ImageAnalysis?
    @Published private(set) var fallbackOcrBlocks: [OcrBlock]?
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

    let image: NSImage
    let imagePath: String
    let baseImageSize: NSSize
    let minZoom: CGFloat
    let maxZoom: CGFloat = 3.0
    let initialMode: PinInitialMode
    let liveTextHandle = PinLiveTextHandle()

    private let ownsTempFile: Bool
    private let client: PinClipClient
    private let locale: ThemeLocaleService
    private let callbacks: PinCallbacks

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
        liveTextAnalysis = nil
        fallbackOcrBlocks = nil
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

    // MARK: - Silent WeChat-Style Live Text (VisionKit + Fallback)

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
        // so fast ANE results feel instantaneous with zero visual clutter.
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

        let cgImage = !detailed && LiveTextAnalyzerService.isSupported
            ? image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            : nil
        liveTextTask = Task { @MainActor [weak self, client, imagePath] in
            defer {
                if !Task.isCancelled {
                    self?.resetLiveTextAnalysis()
                }
            }
            if let previousTask { await previousTask.value }
            guard !Task.isCancelled else { return }
            if let cgImage, let analysis = try? await LiveTextAnalyzerService.analyze(cgImage: cgImage) {
                guard !Task.isCancelled else { return }
                self?.finishLiveTextAnalysis(analysis: analysis, fallbackBlocks: nil)
                return
            }
            guard !Task.isCancelled else { return }
            do {
                let blocks = try await withCheckedThrowingContinuation { continuation in
                    Self.startCoreOcr(client: client, path: imagePath, detailed: detailed, continuation: continuation)
                }
                guard !Task.isCancelled, let self else { return }
                if detailed, blocks.isEmpty, self.liveTextTranscript?.isEmpty == false {
                    self.showToast(self.locale.str(L10n.Pin.ocrEmpty), icon: "exclamationmark.circle.fill")
                } else {
                    self.finishLiveTextAnalysis(analysis: nil, fallbackBlocks: blocks)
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

    private func finishLiveTextAnalysis(analysis: ImageAnalysis?, fallbackBlocks: [OcrBlock]?) {
        let transcript: String
        if let analysis {
            liveTextAnalysis = analysis
            transcript = analysis.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let blocks = fallbackBlocks {
            liveTextAnalysis = nil
            self.fallbackOcrBlocks = blocks
            transcript = blocks
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        } else {
            transcript = ""
        }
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
