import AppKit
import Darwin
import Foundation

enum ClipVisualKind: Equatable {
    case image
    case file(count: Int, firstPath: String)
    case color(hexDisplay: String, red: Double, green: Double, blue: Double, alpha: Double)
    case url(host: String, fullURL: URL)
    case code
    case text
}

struct ClipRowPresentation: Identifiable, Equatable {
    let item: ClipItem
    let quickIndex: Int?
    let visualKind: ClipVisualKind
    let previewText: String
    let charCount: Int
    let metricZh: String
    let metricEn: String
    let relativeTimeZh: String
    let relativeTimeEn: String
    let sourceAppName: String?
    let highlightTerms: [String]

    var id: Int64 { item.id }

    static func == (lhs: ClipRowPresentation, rhs: ClipRowPresentation) -> Bool {
        lhs.item == rhs.item
            && lhs.quickIndex == rhs.quickIndex
            && lhs.visualKind == rhs.visualKind
            && lhs.relativeTimeZh == rhs.relativeTimeZh
            && lhs.sourceAppName == rhs.sourceAppName
            && lhs.highlightTerms == rhs.highlightTerms
    }
}

enum ClipboardFeedbackEvent {
    case pinned(id: Int64, nowPinned: Bool)
    case deleted
    case cleared
    case stackAdded
    case snippetSaved
    case snippetSaveFailed(String)
    case devCopied
    case diffCopied
    case diffNeedTwo
    case qrFailed(tooLong: Bool)
    case textUnavailable
    case filePasteFailed(FilePasteFailure)
    case diffFailed(limit: Bool)
    case diffCopyFailed
}

enum FilePasteFailure {
    case accessDenied
    case unavailable
    case clipboardWriteFailed
    case automaticPasteFailed

    var message: L10nText {
        switch self {
        case .accessDenied: return L10n.Clipboard.fileAccessDenied
        case .unavailable: return L10n.Clipboard.filesUnavailable
        case .clipboardWriteFailed: return L10n.Pin.toastCopyFailed
        case .automaticPasteFailed: return L10n.Clipboard.fileAutoPasteFailed
        }
    }

    init(clipboardError: Error) {
        guard let error = clipboardError as? PinClipCoreError, case .message(let code) = error else {
            self = .clipboardWriteFailed
            return
        }
        switch code {
        case "clipboard_file_access_denied": self = .accessDenied
        case "clipboard_files_unavailable": self = .unavailable
        default: self = .clipboardWriteFailed
        }
    }

    static func checkAccess(to paths: [String]) -> FilePasteFailure? {
        guard !paths.isEmpty else { return .unavailable }
        for path in paths {
            do {
                _ = try FileManager.default.attributesOfItem(atPath: path)
            } catch {
                var underlying: NSError? = error as NSError
                while let failure = underlying {
                    if (failure.domain == NSCocoaErrorDomain && failure.code == CocoaError.Code.fileReadNoPermission.rawValue)
                        || (failure.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(failure.code)) {
                        return .accessDenied
                    }
                    underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError
                }
                return .unavailable
            }
        }
        return nil
    }
}

struct ClipboardDiffInput {
    let left: String
    let right: String
    let semantic: Bool
}

final class ClipboardViewModel: ObservableObject {
    static let filterOrder = ["all", "text", "image", "file", "pinned"]
    enum ResultsState: Equatable { case loading, ready, failed }

    @Published var query: String = "" {
        didSet {
            if query != oldValue {
                pendingArrivalCheck = false
                invalidateResults()
                scheduleReload()
            }
        }
    }
    @Published var filter: String = "all" {
        didSet {
            if filter != oldValue {
                pendingArrivalCheck = false
                invalidateResults()
                reloadNow()
            }
        }
    }
    @Published private(set) var rows: [ClipRowPresentation] = []
    @Published private(set) var resultsState: ResultsState = .loading
    @Published var selectedId: Int64?
    @Published private(set) var focusSearchTrigger: Int = 0
    @Published private(set) var isEditing: Bool = false
    @Published private(set) var isDiffOpen: Bool = false

    // Quick Look preview state (released immediately when closed/hidden)
    @Published private(set) var previewRow: ClipRowPresentation?
    @Published private(set) var previewFullImage: NSImage?
    @Published private(set) var previewFullText: String?
    @Published private(set) var previewDevInspect: DevInspectResult?

    // UI animation hooks (pure AppKit panel subscribes without SwiftUI overhead)
    var onColdStartLoaded: (() -> Void)?
    var onNewItemsArrived: ((Set<Int64>) -> Void)?
    var onAnimateDelete: ((_ itemId: Int64, _ commit: @escaping () -> Void) -> Void)?
    var onAnimatePaste: ((_ itemId: Int64, _ commit: @escaping () -> Void) -> Void)?
    var onFeedback: ((ClipboardFeedbackEvent) -> Void)?
    var onRequestEdit: ((ClipRowPresentation) -> Void)?
    var onCancelEdit: (() -> Void)?
    var onRequestDiff: ((ClipRowPresentation?) -> Void)?
    var onCancelDiff: (() -> Void)?

    private let client: PinClipClient
    private let dismissPanel: (_ restoreFocus: Bool, _ afterClose: (() -> Void)?) -> Void
    private let showFilePasteFailure: (FilePasteFailure) -> Void
    private let onTranslateText: (String) -> Void
    private let onTranslateImage: (String) -> Void
    private let onAnnotateImage: (String) -> Void
    private let onPinText: (String, Bool) -> Void
    private let onPinImage: (String) -> Void
    private var debounceWorkItem: DispatchWorkItem?
    private var previewGeneration: UInt64 = 0
    private var generatingQr = false
    private var reloadGeneration: UInt64 = 0
    private var seenIds: Set<Int64> = []
    private var hasCompletedInitialLoad = false
    private var pendingColdStagger = false
    private var pendingArrivalCheck = false
    private var isPasting = false
    private var pendingFlashPaste: UUID?
    private var pendingFilePaste: UUID?
    private var deletingIds: Set<Int64> = []

    init(
        client: PinClipClient,
        onDismiss: @escaping (_ restoreFocus: Bool, _ afterClose: (() -> Void)?) -> Void,
        showFilePasteFailure: @escaping (FilePasteFailure) -> Void,
        onTranslateText: @escaping (String) -> Void,
        onTranslateImage: @escaping (String) -> Void,
        onAnnotateImage: @escaping (String) -> Void,
        onPinText: @escaping (String, Bool) -> Void,
        onPinImage: @escaping (String) -> Void
    ) {
        self.client = client
        self.dismissPanel = onDismiss
        self.showFilePasteFailure = showFilePasteFailure
        self.onTranslateText = onTranslateText
        self.onTranslateImage = onTranslateImage
        self.onAnnotateImage = onAnnotateImage
        self.onPinText = onPinText
        self.onPinImage = onPinImage
    }

    deinit {
        debounceWorkItem?.cancel()
    }

    private func onDismiss(_ restoreFocus: Bool) {
        dismissPanel(restoreFocus, nil)
    }

    func prepareForOpen() {
        invalidateResults()
        closePreview()
        isEditing = false
        isDiffOpen = false
        isPasting = false
        pendingArrivalCheck = false
        if !hasCompletedInitialLoad {
            pendingColdStagger = true
        }
        query = ""
        filter = "all"
        reloadNow()
        focusSearchTrigger &+= 1
    }

    func handleWillHide() {
        debounceWorkItem?.cancel()
        reloadGeneration &+= 1
        closePreview()
        pendingFlashPaste = nil
        pendingFilePaste = nil
        isEditing = false
        isDiffOpen = false
        isPasting = false
    }

    func handleExternalClipboardChange() {
        pendingArrivalCheck = true
        reloadNow()
    }

    private func invalidateResults() {
        debounceWorkItem?.cancel()
        reloadGeneration &+= 1
        if pendingFlashPaste != nil || pendingFilePaste != nil {
            pendingFlashPaste = nil
            pendingFilePaste = nil
            isPasting = false
        }
        resultsState = .loading
        if previewRow != nil { closePreview() }
    }

    func clearSearchAndFilters() {
        query = ""
        filter = "all"
        focusSearchTrigger &+= 1
    }

    func retrySearch() {
        invalidateResults()
        reloadNow()
        focusSearchTrigger &+= 1
    }

    private func scheduleReload() {
        let work = DispatchWorkItem { [weak self] in
            self?.reloadNow()
        }
        debounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80), execute: work)
    }

    func reloadNow() {
        debounceWorkItem?.cancel()
        reloadGeneration &+= 1
        let gen = reloadGeneration
        let q = query
        let f = filter
        let terms = Self.highlightTerms(from: q)
        let clientRef = client

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let nextItems = try? clientRef.listClipboard(query: q, filter: f, limit: 200, summaryOnly: true)
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let built = nextItems?.enumerated().map { idx, item in
                Self.makePresentation(for: item, index: idx, nowMs: nowMs, highlightTerms: terms)
            }
            DispatchQueue.main.async {
                guard let self, self.reloadGeneration == gen else { return }
                guard let built else {
                    self.rows = []
                    self.selectedId = nil
                    self.closePreview()
                    self.pendingArrivalCheck = false
                    self.resultsState = .failed
                    return
                }
                let incomingIds = Set(built.map(\.id))
                let shouldCheckArrival = self.pendingArrivalCheck && self.hasCompletedInitialLoad
                let newIds: Set<Int64> = shouldCheckArrival ? incomingIds.subtracting(self.seenIds) : []
                self.seenIds.formUnion(incomingIds)
                self.pendingArrivalCheck = false

                let shouldColdStagger = self.pendingColdStagger && !built.isEmpty
                self.pendingColdStagger = false
                self.hasCompletedInitialLoad = true

                self.rows = built
                if self.selectedId == nil || !built.contains(where: { $0.id == self.selectedId }) {
                    self.selectedId = built.first?.id
                }
                if let activePreview = self.previewRow {
                    if let updated = built.first(where: { $0.id == activePreview.id }) {
                        self.previewRow = updated
                    } else {
                        self.closePreview()
                    }
                }
                self.resultsState = .ready

                if shouldColdStagger {
                    self.onColdStartLoaded?()
                } else if !newIds.isEmpty {
                    self.onNewItemsArrived?(newIds)
                }
            }
        }
    }

    func moveSelection(delta: Int) {
        guard resultsState == .ready, !rows.isEmpty else { return }
        guard let currentId = selectedId,
              let idx = rows.firstIndex(where: { $0.id == currentId }) else {
            selectedId = rows.first?.id
            return
        }
        let nextIdx = max(0, min(rows.count - 1, idx + delta))
        selectedId = rows[nextIdx].id
        if previewRow != nil {
            openPreview(for: rows[nextIdx])
        }
    }

    func cycleFilter(reverse: Bool = false) {
        guard let idx = Self.filterOrder.firstIndex(of: filter) else {
            filter = "all"
            return
        }
        let count = Self.filterOrder.count
        let nextIdx = reverse ? (idx - 1 + count) % count : (idx + 1) % count
        filter = Self.filterOrder[nextIdx]
    }

    func pasteSelected() {
        guard !isDiffOpen, let row = selectedRow else { return }
        paste(item: row.item)
    }

    func pasteAtIndex(_ index: Int) {
        guard index >= 0 && index < rows.count else { return }
        paste(item: rows[index].item)
    }

    func paste(item: ClipItem) {
        guard resultsState == .ready, !isPasting else { return }
        if item.isFile {
            pasteFiles(item)
            return
        }
        isPasting = true
        let request = UUID()
        pendingFlashPaste = request
        closePreview()
        PinMotion.haptic(.levelChange)

        let finishPaste: () -> Void = { [weak self] in
            guard let self, self.pendingFlashPaste == request else { return }
            self.pendingFlashPaste = nil
            self.isPasting = false
            self.onDismiss(false)
            DispatchQueue.global(qos: .userInitiated).async { [weak client = self.client] in
                _ = try? client?.copyClipboardItem(id: item.id, autoPaste: true)
            }
        }

        if let animatePaste = onAnimatePaste {
            animatePaste(item.id, finishPaste)
        } else {
            finishPaste()
        }
    }

    private func pasteFiles(_ item: ClipItem) {
        isPasting = true
        let request = UUID()
        pendingFilePaste = request
        let paths = item.file_paths ?? item.content.split(separator: "\n").map(String.init)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let failure = FilePasteFailure.checkAccess(to: paths)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingFilePaste == request else { return }
                self.pendingFilePaste = nil
                if let failure {
                    self.isPasting = false
                    if case .accessDenied = failure {
                        self.showFilePasteFailure(failure)
                    } else {
                        self.onFeedback?(.filePasteFailed(failure))
                    }
                    return
                }
                self.closePreview()
                PinMotion.haptic(.levelChange)
                let reportFailure = self.showFilePasteFailure
                self.dismissPanel(false) { [weak client = self.client] in
                    guard let client else { return }
                    DispatchQueue.global(qos: .userInitiated).async {
                        do {
                            let result = try client.copyClipboardItem(id: item.id, autoPaste: true)
                            if result.needs_permission {
                                DispatchQueue.main.async { _ = try? client.getPermissions(promptAccessibility: true) }
                            } else if !result.pasted {
                                DispatchQueue.main.async { reportFailure(.automaticPasteFailed) }
                            }
                        } catch {
                            let failure = FilePasteFailure(clipboardError: error)
                            DispatchQueue.main.async { reportFailure(failure) }
                        }
                    }
                }
            }
        }
    }

    func togglePreviewForSelected() {
        if previewRow != nil {
            closePreview()
            return
        }
        guard let row = selectedRow else { return }
        openPreview(for: row)
    }

    func openPreview(for row: ClipRowPresentation) {
        previewGeneration &+= 1
        let generation = previewGeneration
        generatingQr = false
        previewFullText = nil
        previewRow = row
        previewFullImage = nil
        if !row.item.isImage && !row.item.isContentTruncated { previewFullText = row.item.content }
        previewDevInspect = nil
        let targetId = row.id
        if row.item.isImage, let path = row.item.image_path ?? row.item.thumbnail_path {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let img = NSImage(contentsOfFile: path)
                DispatchQueue.main.async {
                    guard let self, self.previewGeneration == generation, self.previewRow?.id == targetId else { return }
                    self.previewFullImage = img
                }
            }
        } else if !row.item.isImage {
            let clientRef = client
            let isTruncated = row.item.isContentTruncated
            let fallbackText = row.item.content
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let full = isTruncated
                    ? (try? clientRef.getClipboardContent(id: targetId))
                    : Optional(fallbackText) else {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.previewGeneration == generation else { return }
                        self.onFeedback?(.textUnavailable)
                    }
                    return
                }
                let inspect = clientRef.devInspectText(full)
                DispatchQueue.main.async {
                    guard let self, self.previewGeneration == generation, self.previewRow?.id == targetId else { return }
                    if isTruncated {
                        self.previewFullText = full
                    }
                    self.previewDevInspect = inspect
                }
            }
        }
    }

    func closePreview() {
        previewGeneration &+= 1
        generatingQr = false
        previewRow = nil
        previewFullImage = nil
        previewFullText = nil
        previewDevInspect = nil
    }

    /// Copies transformed text to system clipboard without writing back to history.
    func copyTransformedText(_ text: String) {
        guard !text.isEmpty else { return }
        PinMotion.haptic(.levelChange)
        let clientRef = client
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? clientRef.copyClipboardText(text, autoPaste: false)
        }
        onFeedback?(.devCopied)
    }

    func pinTextToScreen(_ text: String, isCode: Bool) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        closePreview()
        isDiffOpen = false
        onDismiss(false)
        onPinText(text, isCode)
    }

    func pinQrToScreen(_ text: String, id: Int64) {
        guard previewRow?.id == id, previewFullText != nil, !generatingQr,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        generatingQr = true
        let generation = previewGeneration
        let clientRef = client
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try clientRef.devGenerateQrPng(text: text, size: 340) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.previewGeneration == generation else {
                    if case .success(let image) = result {
                        try? FileManager.default.removeItem(atPath: image.png_path)
                    }
                    return
                }
                self.generatingQr = false
                switch result {
                case .success(let image):
                    self.closePreview()
                    self.onDismiss(false)
                    self.onPinImage(image.png_path)
                case .failure(let error):
                    self.onFeedback?(.qrFailed(tooLong: error.localizedDescription == "qr_too_long"))
                }
            }
        }
    }

    func beginDiff() { isDiffOpen = true }
    func endDiff() { isDiffOpen = false }

    func diffSelected() {
        guard let anchor = previewRow ?? selectedRow, !anchor.item.isImage else { return }
        closePreview()
        onRequestDiff?(anchor)
    }

    func copyDiffPatch(_ patch: String, completion: @escaping (Bool) -> Void) {
        let clientRef = client
        DispatchQueue.global(qos: .userInitiated).async {
            let copied = (try? clientRef.copyClipboardText(patch, autoPaste: false)) != nil
            DispatchQueue.main.async { completion(copied) }
        }
    }

    func notifyDiffNeedTwo() {
        onFeedback?(.diffNeedTwo)
    }

    func runDiff(_ input: ClipboardDiffInput, completion: @escaping (Result<TextDiffResult, Error>) -> Void) {
        let clientRef = client
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try clientRef.devDiffText(left: input.left, right: input.right, semanticJson: input.semantic)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func makeDiffPatch(_ input: ClipboardDiffInput, completion: @escaping (String?) -> Void) {
        let clientRef = client
        DispatchQueue.global(qos: .userInitiated).async {
            let patch = try? clientRef.devDiffPatch(left: input.left, right: input.right, semanticJson: input.semantic)
            DispatchQueue.main.async { completion(patch) }
        }
    }

    func loadFullContent(id: Int64, fallback: String, isTruncated: Bool, completion: @escaping (String?) -> Void) {
        if !isTruncated {
            completion(fallback)
            return
        }
        let clientRef = client
        DispatchQueue.global(qos: .userInitiated).async {
            let full = try? clientRef.getClipboardContent(id: id)
            DispatchQueue.main.async { completion(full) }
        }
    }

    func pinSelectedTextToScreen() {
        guard let row = selectedRow, !row.item.isImage else { return }
        let isCode = row.visualKind == .code
        if row.item.isContentTruncated {
            loadFullContent(for: row.item) { [weak self] full in
                self?.pinTextToScreen(full, isCode: isCode)
            }
        } else {
            pinTextToScreen(row.item.content, isCode: isCode)
        }
    }

    func openURL(_ url: URL) {
        onDismiss(false)
        NSWorkspace.shared.open(url)
    }

    func togglePinSelected() {
        guard let row = selectedRow else { return }
        togglePin(item: row.item)
    }

    func togglePin(item: ClipItem) {
        let nowPinned = (try? client.togglePin(id: item.id)) ?? !item.pinned
        PinMotion.haptic(.alignment)
        onFeedback?(.pinned(id: item.id, nowPinned: nowPinned))
        reloadNow()
    }

    func deleteSelected() {
        guard let row = selectedRow else { return }
        delete(item: row.item)
    }

    func delete(item: ClipItem) {
        guard resultsState == .ready, !deletingIds.contains(item.id) else { return }
        deletingIds.insert(item.id)

        let commitDelete: () -> Void = { [weak self] in
            guard let self else { return }
            self.deletingIds.remove(item.id)
            try? self.client.deleteItem(id: item.id)
            self.onFeedback?(.deleted)
            self.reloadNow()
        }

        if let animateDelete = onAnimateDelete {
            animateDelete(item.id, commitDelete)
        } else {
            commitDelete()
        }
    }

    func annotateImage(item: ClipItem) {
        guard item.isImage, let path = item.image_path, !path.isEmpty else { return }
        closePreview()
        onDismiss(false)
        onAnnotateImage(path)
    }

    func translate(item: ClipItem) {
        closePreview()
        onDismiss(false)
        if item.isImage {
            if let path = item.image_path, !path.isEmpty {
                onTranslateImage(path)
            }
            return
        }
        if item.isContentTruncated {
            let clientRef = client
            let fallback = item.content
            let callback = onTranslateText
            DispatchQueue.global(qos: .userInitiated).async {
                let full = (try? clientRef.getClipboardContent(id: item.id)) ?? fallback
                DispatchQueue.main.async {
                    callback(full)
                }
            }
        } else {
            onTranslateText(item.content)
        }
    }

    // MARK: - Edit & Paste

    func beginEditing() {
        isEditing = true
    }

    func endEditing() {
        isEditing = false
    }

    func editSelected() {
        guard let row = selectedRow else { return }
        closePreview()
        onRequestEdit?(row)
    }

    func saveSnippet(id: Int64, note: String, content: String?) -> Bool {
        do {
            _ = try client.updateClipboardSnippet(id: id, note: note, content: content)
            onFeedback?(.snippetSaved)
            reloadNow()
            return true
        } catch {
            onFeedback?(.snippetSaveFailed(error.localizedDescription))
            return false
        }
    }

    @discardableResult
    func pasteSelectedFilePaths() -> Bool {
        guard let row = selectedRow, row.item.isFile else { return false }
        pasteFilePaths(item: row.item)
        return true
    }

    func pasteFilePaths(item: ClipItem) {
        guard resultsState == .ready, !isPasting, item.isFile else { return }
        isPasting = true
        closePreview()
        PinMotion.haptic(.levelChange)
        onDismiss(false)
        DispatchQueue.global(qos: .userInitiated).async { [weak client = self.client] in
            _ = try? client?.copyClipboardFilePaths(id: item.id, autoPaste: true)
        }
    }

    func loadFullContent(for item: ClipItem, completion: @escaping (String) -> Void) {
        if !item.isContentTruncated {
            completion(item.content)
            return
        }
        let fallback = item.content
        let clientRef = client
        DispatchQueue.global(qos: .userInitiated).async {
            let full = (try? clientRef.getClipboardContent(id: item.id)) ?? fallback
            DispatchQueue.main.async { completion(full) }
        }
    }

    func fullTextForDrag(item: ClipItem) -> String? {
        if !item.isContentTruncated { return item.content }
        return (try? client.getClipboardContent(id: item.id)) ?? item.content
    }

    /// Pastes user-edited text into the active app without touching history.
    func pasteEditedText(_ text: String) {
        guard resultsState == .ready, !isPasting, !text.isEmpty else { return }
        isPasting = true
        closePreview()
        PinMotion.haptic(.levelChange)
        onDismiss(false)
        DispatchQueue.global(qos: .userInitiated).async { [weak client = self.client] in
            _ = try? client?.copyClipboardText(text, autoPaste: true)
        }
    }

    func clearUnpinned() {
        closePreview()
        try? client.clearUnpinned()
        onFeedback?(.cleared)
        reloadNow()
    }

    func enqueueSelectedToPasteStack() {
        guard let row = selectedRow else { return }
        enqueueToPasteStack(item: row.item)
    }

    func enqueueToPasteStack(item: ClipItem) {
        do {
            _ = try client.pasteStackEnqueue(id: item.id)
            onFeedback?(.stackAdded)
        } catch {
            // ignore
        }
    }

    func startPasteStack() {
        _ = try? client.pasteStackStart()
        onDismiss(true)
    }

    func handleEscape() {
        if isDiffOpen {
            if let onCancelDiff {
                onCancelDiff()
            } else {
                endDiff()
            }
        } else if isEditing {
            if let onCancelEdit {
                onCancelEdit()
            } else {
                endEditing()
            }
        } else if previewRow != nil {
            closePreview()
        } else {
            onDismiss(true)
        }
    }

    private var selectedRow: ClipRowPresentation? {
        guard resultsState == .ready else { return nil }
        return rows.first(where: { $0.id == selectedId }) ?? rows.first
    }

    // MARK: - Smart Content Classification (computed once per reload, zero work in SwiftUI body)

    private static func makePresentation(for item: ClipItem, index: Int, nowMs: Int64, highlightTerms: [String]) -> ClipRowPresentation {
        let (zhTime, enTime) = formatRelativeTime(timestampMs: item.updated_at, nowMs: nowMs)
        let quickIdx = index < 9 ? index + 1 : nil
        if item.isImage {
            let dim = (item.image_width != nil && item.image_height != nil)
                ? "· \(item.image_width!)×\(item.image_height!)"
                : ""
            return ClipRowPresentation(
                item: item,
                quickIndex: quickIdx,
                visualKind: .image,
                previewText: "",
                charCount: 0,
                metricZh: dim,
                metricEn: dim,
                relativeTimeZh: zhTime,
                relativeTimeEn: enTime,
                sourceAppName: item.source_app_name,
                highlightTerms: highlightTerms
            )
        }

        // Fast path: consume pre-computed Rust core classification & summary
        if item.isFile {
            let paths = item.file_paths ?? item.content
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let firstPath = paths.first ?? item.content
            let count = max(1, paths.count)
            let preview = item.preview_text ?? URL(fileURLWithPath: firstPath).lastPathComponent
            return ClipRowPresentation(
                item: item,
                quickIndex: quickIdx,
                visualKind: .file(count: count, firstPath: firstPath),
                previewText: preview,
                charCount: count,
                metricZh: "· \(count) \(L10n.Clipboard.fileCountUnit.zh)",
                metricEn: "· \(count) \(L10n.Clipboard.fileCountUnit.en)",
                relativeTimeZh: zhTime,
                relativeTimeEn: enTime,
                sourceAppName: item.source_app_name,
                highlightTerms: highlightTerms
            )
        }

        if let rustKind = item.visual_kind {
            let count = Int(item.char_count ?? UInt32(item.content.count))
            let preview = item.preview_text ?? item.content
            let visualKind: ClipVisualKind
            if rustKind == "color", let rgba = item.color_rgba, rgba.count == 4 {
                visualKind = .color(
                    hexDisplay: preview,
                    red: Double(rgba[0]) / 255.0,
                    green: Double(rgba[1]) / 255.0,
                    blue: Double(rgba[2]) / 255.0,
                    alpha: Double(rgba[3]) / 255.0
                )
            } else if rustKind == "url",
                      let host = item.url_host, !host.isEmpty,
                      let url = URL(string: item.content.trimmingCharacters(in: .whitespacesAndNewlines)) {
                visualKind = .url(host: host, fullURL: url)
            } else if rustKind == "code" {
                visualKind = .code
            } else {
                visualKind = .text
            }
            return ClipRowPresentation(
                item: item,
                quickIndex: quickIdx,
                visualKind: visualKind,
                previewText: preview,
                charCount: count,
                metricZh: count > 0 ? "· \(count) \(L10n.Clipboard.unitCharShort.zh)" : "",
                metricEn: count > 0 ? "· \(count) \(L10n.Clipboard.unitCharShort.en)" : "",
                relativeTimeZh: zhTime,
                relativeTimeEn: enTime,
                sourceAppName: item.source_app_name,
                highlightTerms: highlightTerms
            )
        }

        let trimmed = item.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = classifyText(trimmed)
        let compactPreview = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .prefix(3)
            .joined(separator: "\n")
        let count = item.content.count

        return ClipRowPresentation(
            item: item,
            quickIndex: quickIdx,
            visualKind: kind,
            previewText: compactPreview.isEmpty ? trimmed : compactPreview,
            charCount: count,
            metricZh: count > 0 ? "· \(count) \(L10n.Clipboard.unitCharShort.zh)" : "",
            metricEn: count > 0 ? "· \(count) \(L10n.Clipboard.unitCharShort.en)" : "",
            relativeTimeZh: zhTime,
            relativeTimeEn: enTime,
            sourceAppName: item.source_app_name,
            highlightTerms: highlightTerms
        )
    }

    /// Plain keywords from the search box, skipping `type:` / `kind:` / `app:` filter tokens.
    private static func highlightTerms(from query: String) -> [String] {
        query.split(whereSeparator: { $0.isWhitespace }).compactMap { raw in
            let token = String(raw)
            let lower = token.lowercased()
            if lower.hasPrefix("type:") || lower.hasPrefix("kind:") || lower.hasPrefix("app:") {
                return nil
            }
            return token
        }
    }

    private static func classifyText(_ trimmed: String) -> ClipVisualKind {
        if trimmed.count <= 40, let color = parseColor(trimmed) {
            return color
        }
        if !trimmed.contains("\n"), !trimmed.contains(" "),
           trimmed.count <= 2048,
           (trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://")),
           let url = URL(string: trimmed),
           let host = url.host, !host.isEmpty {
            return .url(host: host, fullURL: url)
        }
        if looksLikeCode(trimmed) {
            return .code
        }
        return .text
    }

    private static func parseColor(_ s: String) -> ClipVisualKind? {
        if s.hasPrefix("#") {
            let hex = String(s.dropFirst())
            guard hex.allSatisfy({ $0.isHexDigit }) else { return nil }
            if hex.count == 3, let val = UInt32(hex, radix: 16) {
                let r = Double((val >> 8) & 0xF) / 15.0
                let g = Double((val >> 4) & 0xF) / 15.0
                let b = Double(val & 0xF) / 15.0
                return .color(hexDisplay: s.uppercased(), red: r, green: g, blue: b, alpha: 1.0)
            }
            if hex.count == 6, let val = UInt32(hex, radix: 16) {
                let r = Double((val >> 16) & 0xFF) / 255.0
                let g = Double((val >> 8) & 0xFF) / 255.0
                let b = Double(val & 0xFF) / 255.0
                return .color(hexDisplay: s.uppercased(), red: r, green: g, blue: b, alpha: 1.0)
            }
            if hex.count == 8, let val = UInt32(hex, radix: 16) {
                let r = Double((val >> 24) & 0xFF) / 255.0
                let g = Double((val >> 16) & 0xFF) / 255.0
                let b = Double((val >> 8) & 0xFF) / 255.0
                let a = Double(val & 0xFF) / 255.0
                return .color(hexDisplay: s.uppercased(), red: r, green: g, blue: b, alpha: a)
            }
        }
        let lower = s.lowercased()
        if (lower.hasPrefix("rgb(") || lower.hasPrefix("rgba(")), lower.hasSuffix(")") {
            let startIdx = lower.firstIndex(of: "(")!
            let inner = lower[lower.index(after: startIdx)..<lower.index(before: lower.endIndex)]
            let parts = inner.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count == 3 || parts.count == 4 {
                let r = min(max(parts[0], 0), 255) / 255.0
                let g = min(max(parts[1], 0), 255) / 255.0
                let b = min(max(parts[2], 0), 255) / 255.0
                let a = parts.count == 4 ? min(max(parts[3], 0), 1) : 1.0
                return .color(hexDisplay: s, red: r, green: g, blue: b, alpha: a)
            }
        }
        return nil
    }

    private static func looksLikeCode(_ s: String) -> Bool {
        if (s.hasPrefix("{") && s.hasSuffix("}")) || (s.hasPrefix("[") && s.hasSuffix("]")) {
            return s.contains(":") || s.contains("\"")
        }
        let prefixes = ["func ", "fn ", "const ", "let ", "var ", "import ", "export ", "class ", "struct ", "enum ", "def ", "SELECT ", "curl ", "git ", "docker ", "cargo ", "swift ", "npm ", "#!/"]
        if prefixes.contains(where: { s.hasPrefix($0) }) {
            return true
        }
        if s.contains("\n") && (s.contains("->") || s.contains("=>") || s.contains("();") || s.contains(" {\n")) {
            return true
        }
        return false
    }

    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd"
        return f
    }()

    private static func formatRelativeTime(timestampMs: Int64, nowMs: Int64) -> (String, String) {
        let diffSec = max(0, (nowMs - timestampMs) / 1000)
        if diffSec < 45 {
            return (L10n.Clipboard.timeJustNow.zh, L10n.Clipboard.timeJustNow.en)
        }
        if diffSec < 3600 {
            let mins = diffSec / 60
            return ("\(mins)\(L10n.Clipboard.timeMinsSuffix.zh)", "\(mins)\(L10n.Clipboard.timeMinsSuffix.en)")
        }
        if diffSec < 86400 {
            let hrs = diffSec / 3600
            return ("\(hrs)\(L10n.Clipboard.timeHoursSuffix.zh)", "\(hrs)\(L10n.Clipboard.timeHoursSuffix.en)")
        }
        let days = diffSec / 86400
        if days == 1 {
            return (L10n.Clipboard.timeYesterday.zh, L10n.Clipboard.timeYesterday.en)
        }
        if days < 7 {
            return ("\(days)\(L10n.Clipboard.timeDaysSuffix.zh)", "\(days)\(L10n.Clipboard.timeDaysSuffix.en)")
        }
        let date = Date(timeIntervalSince1970: Double(timestampMs) / 1000.0)
        let formatted = shortDateFormatter.string(from: date)
        return (formatted, formatted)
    }
}
