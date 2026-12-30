import AppKit
import Foundation

final class TranslateViewModel: ObservableObject {
    @Published var sourceText: String = ""
    @Published private(set) var translatedText: String = ""
    @Published var targetLang: String = "auto"
    @Published var selectedProviderId: String?
    @Published var scene: String = "standard"
    @Published var compareMode: Bool = false
    @Published private(set) var multiResults: [MultiTranslateItem] = []
    @Published private(set) var plugins: [TranslatorPluginView] = []
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var isStreaming: Bool = false
    @Published private(set) var detectedSourceLang: String?
    @Published private(set) var resolvedTargetLang: String?
    @Published private(set) var lastProviderId: String?
    @Published private(set) var fallbackFromProviderId: String?
    @Published private(set) var dictionary: DictionaryEntry?
    @Published private(set) var currentHistoryId: Int64?
    @Published private(set) var isCurrentStarred: Bool = false
    @Published private(set) var noticeL10n: L10nText?
    @Published private(set) var errorMessage: String?
    @Published private(set) var errorCounter: Int = 0
    @Published private(set) var resultRevision: Int = 0
    @Published private(set) var identifierVariants: [IdentifierVariant] = []
    @Published private(set) var hudL10n: L10nText?

    let speech = SpeechService()

    @Published private(set) var imagePath: String?
    @Published private(set) var loadedImage: NSImage?
    @Published private(set) var imageResult: ImageTranslateFileResult?
    @Published var imageViewMode: Int = 0 // 0=overlay, 1=original live-text, 2=bilingual

    private let client: PinClipClient
    private var ownedTempImagePath: String?
    private var requestGeneration: UInt64 = 0
    private var activeStreamJobId: UInt64?
    private var hudClearWorkItem: DispatchWorkItem?
    private var autoCloseWorkItem: DispatchWorkItem?
    /// Assigned by the panel controller; used to dismiss the popup after copying.
    var onRequestClose: (() -> Void)?
    /// Assigned by the panel controller; pins translated text to a desktop Text Pin.
    var onPinText: ((String, Bool) -> Void)?

    init(client: PinClipClient) {
        self.client = client
        refreshPlugins()
    }

    deinit {
        cancelActiveStream()
        speech.stop()
        hudClearWorkItem?.cancel()
        autoCloseWorkItem?.cancel()
        cleanupOwnedTempImage()
    }

    func cancelActiveStream() {
        let hadActiveStream = activeStreamJobId != nil || isStreaming
        activeStreamJobId = nil
        isStreaming = false
        if hadActiveStream {
            client.cancelTranslateStream()
        }
    }

    private func showHud(_ entry: L10nText) {
        hudClearWorkItem?.cancel()
        hudL10n = entry
        let work = DispatchWorkItem { [weak self] in
            self?.hudL10n = nil
        }
        hudClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    var canCompare: Bool {
        plugins.filter { $0.configured }.count >= 2
    }

    var showLlmSceneHint: Bool {
        guard scene != "standard" else { return false }
        if compareMode {
            let active = plugins.filter { $0.configured }.prefix(3)
            return !active.contains(where: { $0.isLlm })
        }
        guard let selected = plugins.first(where: { $0.id == selectedProviderId }) else { return false }
        return !selected.isLlm
    }

    func refreshPlugins() {
        let enabled = (try? client.listPlugins().filter { $0.enabled }) ?? []
        plugins = enabled
        if !canCompare && compareMode {
            compareMode = false
        }
        if let current = selectedProviderId, enabled.contains(where: { $0.id == current }) {
            return
        }
        selectedProviderId = enabled.first(where: { $0.is_default })?.id ?? enabled.first?.id
    }

    func openForText(_ text: String) {
        cancelActiveStream()
        speech.stop()
        cancelAutoClose()
        cleanupOwnedTempImage()
        imagePath = nil
        loadedImage = nil
        imageResult = nil
        errorMessage = nil
        sourceText = text
        translatedText = ""
        multiResults = []
        identifierVariants = []
        dictionary = nil
        currentHistoryId = nil
        isCurrentStarred = false
        detectedSourceLang = nil
        resolvedTargetLang = nil
        lastProviderId = nil
        fallbackFromProviderId = nil
        noticeL10n = nil
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            translateCurrentText()
        }
    }

    func openForImage(at path: String, isOwnedTempFile: Bool) {
        cancelActiveStream()
        speech.stop()
        cancelAutoClose()
        cleanupOwnedTempImage()
        if isOwnedTempFile {
            ownedTempImagePath = path
        }
        compareMode = false
        sourceText = ""
        translatedText = ""
        multiResults = []
        identifierVariants = []
        dictionary = nil
        currentHistoryId = nil
        isCurrentStarred = false
        imagePath = path
        imageResult = nil
        errorMessage = nil
        detectedSourceLang = nil
        resolvedTargetLang = nil
        lastProviderId = nil
        fallbackFromProviderId = nil
        noticeL10n = nil
        loadedImage = NSImage(contentsOfFile: path)
        translateImage(at: path)
    }

    func runPrimaryAction() {
        if let result = imageResult, !result.blocks.isEmpty {
            retranslateCurrentBlocks()
        } else if let path = imagePath {
            translateImage(at: path)
        } else {
            translateCurrentText()
        }
    }

    func translateCurrentText() {
        let text = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        cancelAutoClose()

        requestGeneration &+= 1
        let gen = requestGeneration
        cancelActiveStream()
        isLoading = true
        identifierVariants = []
        dictionary = nil
        currentHistoryId = nil
        isCurrentStarred = false
        errorMessage = nil
        fallbackFromProviderId = nil
        noticeL10n = nil
        let provider = selectedProviderId
        let target = targetLang
        let activeScene = scene
        let useCompare = compareMode && canCompare
        let clientRef = client

        if useCompare {
            multiResults = []
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    let res = try clientRef.translateTextMulti(text, targetLang: target, scene: activeScene)
                    DispatchQueue.main.async {
                        guard let self, self.requestGeneration == gen else { return }
                        self.isLoading = false
                        self.multiResults = res.results
                        self.translatedText = res.results.first(where: { $0.translated_text != nil })?.translated_text ?? ""
                        self.resultRevision &+= 1
                        self.lastProviderId = nil
                        self.detectedSourceLang = res.detected_source_lang
                        self.resolvedTargetLang = res.resolved_target_lang
                    }
                } catch {
                    DispatchQueue.main.async {
                        guard let self, self.requestGeneration == gen else { return }
                        self.isLoading = false
                        self.errorMessage = error.localizedDescription
                        self.errorCounter &+= 1
                    }
                }
            }
            return
        }

        multiResults = []
        translatedText = ""
        do {
            let jobId = try client.startTranslateStream(
                text,
                providerId: provider,
                targetLang: target,
                scene: activeScene
            )
            activeStreamJobId = jobId
            isStreaming = true
        } catch {
            isLoading = false
            isStreaming = false
            errorMessage = error.localizedDescription
            errorCounter &+= 1
        }
    }

    func handleStreamUpdated() {
        guard let jobId = activeStreamJobId else { return }
        let snap: TranslateStreamSnapshot?
        do {
            snap = try client.getTranslateStreamState(jobId: jobId)
        } catch {
            activeStreamJobId = nil
            isLoading = false
            isStreaming = false
            errorMessage = error.localizedDescription
            errorCounter &+= 1
            return
        }
        guard let snap, snap.job_id == jobId else { return }

        switch snap.status {
        case "streaming":
            translatedText = snap.text
            if !snap.text.isEmpty {
                isLoading = false
            }
            if let p = snap.provider_id { lastProviderId = p }
            if let det = snap.detected_source_lang { detectedSourceLang = det }
            if let tgt = snap.resolved_target_lang { resolvedTargetLang = tgt }

        case "done":
            let gen = requestGeneration
            activeStreamJobId = nil
            isLoading = false
            isStreaming = false
            translatedText = snap.text
            dictionary = (snap.dictionary?.isEmpty == false) ? snap.dictionary : nil
            currentHistoryId = snap.history_id
            isCurrentStarred = snap.history_starred ?? false
            lastProviderId = snap.provider_id
            fallbackFromProviderId = snap.fallback_from
            detectedSourceLang = snap.detected_source_lang
            resolvedTargetLang = snap.resolved_target_lang
            resultRevision &+= 1
            let finalText = snap.text
            let clientRef = client
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let variants = clientRef.devIdentifierCases(finalText)
                DispatchQueue.main.async {
                    guard let self, self.requestGeneration == gen else { return }
                    self.identifierVariants = variants
                }
            }

        case "error":
            activeStreamJobId = nil
            isLoading = false
            isStreaming = false
            errorMessage = snap.error ?? "Translation failed"
            errorCounter &+= 1

        default:
            activeStreamJobId = nil
            isLoading = false
            isStreaming = false
        }
    }

    func translateImage(at path: String) {
        cancelActiveStream()
        requestGeneration &+= 1
        let gen = requestGeneration
        isLoading = true
        identifierVariants = []
        errorMessage = nil
        fallbackFromProviderId = nil
        noticeL10n = nil
        let provider = selectedProviderId
        let target = targetLang
        let clientRef = client

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let res = try clientRef.translateImageFile(path, providerId: provider, targetLang: target)
                DispatchQueue.main.async {
                    guard let self, self.requestGeneration == gen else { return }
                    self.isLoading = false
                    self.imageResult = res
                    self.resultRevision &+= 1
                    self.lastProviderId = res.provider_id
                    self.fallbackFromProviderId = res.fallback_from
                    self.detectedSourceLang = res.detected_source_lang
                    self.resolvedTargetLang = res.resolved_target_lang
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.requestGeneration == gen else { return }
                    self.isLoading = false
                    self.errorMessage = error.localizedDescription
                    self.errorCounter &+= 1
                }
            }
        }
    }

    func retranslateCurrentBlocks() {
        guard let existing = imageResult, !existing.blocks.isEmpty else {
            if let path = imagePath {
                translateImage(at: path)
            }
            return
        }

        cancelActiveStream()
        requestGeneration &+= 1
        let gen = requestGeneration
        isLoading = true
        identifierVariants = []
        errorMessage = nil
        fallbackFromProviderId = nil
        noticeL10n = nil
        let provider = selectedProviderId
        let target = targetLang
        let clientRef = client

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let res = try clientRef.retranslateBlocks(existing.blocks, providerId: provider, targetLang: target)
                DispatchQueue.main.async {
                    guard let self, self.requestGeneration == gen else { return }
                    self.isLoading = false
                    self.imageResult = ImageTranslateFileResult(
                        png_path: existing.png_path,
                        image_width: existing.image_width,
                        image_height: existing.image_height,
                        provider_id: res.provider_id,
                        detected_source_lang: res.detected_source_lang,
                        resolved_target_lang: res.resolved_target_lang,
                        fallback_from: res.fallback_from,
                        blocks: res.blocks
                    )
                    self.resultRevision &+= 1
                    self.lastProviderId = res.provider_id
                    self.fallbackFromProviderId = res.fallback_from
                    self.detectedSourceLang = res.detected_source_lang
                    self.resolvedTargetLang = res.resolved_target_lang
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.requestGeneration == gen else { return }
                    self.isLoading = false
                    self.errorMessage = error.localizedDescription
                    self.errorCounter &+= 1
                }
            }
        }
    }

    func copyTranslatedText() {
        copySpecificText(translatedText)
    }

    func copySpecificText(_ text: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        noticeL10n = L10n.Translate.copiedSingle
        showHud(L10n.Translate.copiedSingle)
        scheduleAutoClose()
    }

    /// Dismisses the translate window and pastes the translated text directly back over
    /// the previously focused application's selection.
    func replaceOriginalWithTranslated() {
        replaceOriginalWith(translatedText)
    }

    func replaceOriginalWith(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        cancelActiveStream()
        speech.stop()
        cancelAutoClose()
        PinMotion.haptic(.levelChange)
        let clientRef = client
        onRequestClose?()
        DispatchQueue.global(qos: .userInitiated).async {
            if let res = try? clientRef.copyClipboardText(text, autoPaste: true), res.needs_permission {
                DispatchQueue.main.async {
                    _ = try? clientRef.getPermissions(promptAccessibility: true)
                }
            }
        }
    }

    func pinSpecificText(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        cancelAutoClose()
        PinMotion.haptic(.alignment)
        let isCode = text.contains("\n") && (text.contains("{") || text.contains("func ") || text.contains("const ") || text.contains("def "))
        onPinText?(text, isCode)
        noticeL10n = L10n.Translate.pinnedToast
        showHud(L10n.Translate.pinnedToast)
    }

    func toggleSpeakSpecificResult(_ text: String, lang: String?) {
        speech.toggleSpeak(text, languageCode: lang ?? resolvedTargetLang ?? targetLang, target: .result)
    }

    func toggleStarCurrent() {
        guard let id = currentHistoryId else { return }
        do {
            let nowStarred = try client.toggleTranslateHistoryStar(id: id)
            isCurrentStarred = nowStarred
            PinMotion.haptic(.alignment)
            let entry = nowStarred ? L10n.Translate.starredToast : L10n.Translate.unstarredToast
            noticeL10n = entry
            showHud(entry)
        } catch {
            errorMessage = error.localizedDescription
            errorCounter &+= 1
        }
    }

    func copyDictionaryTerm(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(trimmed, forType: .string)
        PinMotion.haptic(.generic)
        noticeL10n = L10n.Translate.dictCopied
        showHud(L10n.Translate.dictCopied)
    }

    func toggleSpeakSource() {
        speech.toggleSpeak(sourceText, languageCode: detectedSourceLang, target: .source)
    }

    func toggleSpeakResult() {
        speech.toggleSpeak(translatedText, languageCode: resolvedTargetLang ?? targetLang, target: .result)
    }

    /// Pins the current translated result (text mode or joined image blocks) as a floating desktop Text Pin.
    func pinTranslatedResult() {
        let text: String
        if let blocks = imageResult?.blocks, !blocks.isEmpty {
            text = blocks.map(\.translated).joined(separator: "\n")
        } else {
            text = translatedText
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        cancelAutoClose()
        PinMotion.haptic(.alignment)
        let isCode = text.contains("\n") && (text.contains("{") || text.contains("func ") || text.contains("const ") || text.contains("def "))
        onPinText?(text, isCode)
        noticeL10n = L10n.Translate.pinnedToast
        showHud(L10n.Translate.pinnedToast)
    }

    func providerDisplayName(_ id: String) -> String {
        plugins.first(where: { $0.id == id })?.name ?? id
    }

    func copyIdentifier(_ variant: IdentifierVariant) {
        guard !variant.value.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(variant.value, forType: .string)
        noticeL10n = L10n.Translate.namingCopied
        showHud(L10n.Translate.namingCopied)
        scheduleAutoClose()
    }

    /// Dismisses the translate popup shortly after copying the translated text,
    /// leaving enough time for the check-mark morph + HUD feedback to read.
    private func scheduleAutoClose() {
        cancelAutoClose()
        let work = DispatchWorkItem { [weak self] in
            self?.autoCloseWorkItem = nil
            self?.onRequestClose?()
        }
        autoCloseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    private func cancelAutoClose() {
        autoCloseWorkItem?.cancel()
        autoCloseWorkItem = nil
    }

    func copyAllImageText(translated: Bool) {
        guard let blocks = imageResult?.blocks, !blocks.isEmpty else { return }
        let joined = blocks.map { translated ? $0.translated : $0.original }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(joined, forType: .string)
        let entry = translated ? L10n.Translate.copiedTrans : L10n.Translate.copiedOrig
        noticeL10n = entry
        showHud(entry)
    }

    static func localizedLangName(_ rawCode: String, locale: ThemeLocaleService) -> String {
        let lower = rawCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "zh", "zh-cn", "zh-hans":
            return locale.str(L10n.Translate.langZhCn)
        case "zh-tw", "zh-hk", "zh-hant":
            return locale.str(L10n.Translate.langZhTw)
        case "ja", "jp":
            return locale.str(L10n.Translate.langJa)
        case "ko", "kr":
            return locale.str(L10n.Translate.langKo)
        default:
            if lower == "en" || lower.hasPrefix("en-") {
                return locale.str(L10n.Translate.langEn)
            }
            let appLocale = Locale(identifier: locale.isChinese ? "zh-Hans" : "en")
            return appLocale.localizedString(forLanguageCode: rawCode) ?? rawCode
        }
    }

    var ocrBlocksForLiveText: [OcrBlock] {
        (imageResult?.blocks ?? []).map { blk in
            OcrBlock(
                text: blk.original,
                x: blk.x,
                y: blk.y,
                width: blk.width,
                height: blk.height,
                bg_color: blk.bg_color,
                text_color: blk.text_color
            )
        }
    }

    private func cleanupOwnedTempImage() {
        if let path = ownedTempImagePath {
            try? FileManager.default.removeItem(atPath: path)
            ownedTempImagePath = nil
        }
    }
}
