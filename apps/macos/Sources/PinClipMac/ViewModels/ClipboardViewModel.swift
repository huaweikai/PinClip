import AppKit
import Foundation

enum ClipVisualKind: Equatable {
    case image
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

    var id: Int64 { item.id }

    static func == (lhs: ClipRowPresentation, rhs: ClipRowPresentation) -> Bool {
        lhs.item == rhs.item
            && lhs.quickIndex == rhs.quickIndex
            && lhs.visualKind == rhs.visualKind
            && lhs.relativeTimeZh == rhs.relativeTimeZh
    }
}

final class ClipboardViewModel: ObservableObject {
    static let filterOrder = ["all", "text", "image", "pinned"]

    @Published var query: String = "" {
        didSet {
            if query != oldValue {
                scheduleReload(debounced: true)
            }
        }
    }
    @Published var filter: String = "all" {
        didSet {
            if filter != oldValue {
                reloadNow()
            }
        }
    }
    @Published private(set) var rows: [ClipRowPresentation] = []
    @Published var selectedId: Int64?
    @Published private(set) var focusSearchTrigger: Int = 0

    // Quick Look preview state (released immediately when closed/hidden)
    @Published private(set) var previewRow: ClipRowPresentation?
    @Published private(set) var previewFullImage: NSImage?

    private let client: PinClipClient
    private let onDismiss: (_ restoreFocus: Bool) -> Void
    private let onTranslateText: (String) -> Void
    private var debounceWorkItem: DispatchWorkItem?

    init(
        client: PinClipClient,
        onDismiss: @escaping (_ restoreFocus: Bool) -> Void,
        onTranslateText: @escaping (String) -> Void
    ) {
        self.client = client
        self.onDismiss = onDismiss
        self.onTranslateText = onTranslateText
    }

    deinit {
        debounceWorkItem?.cancel()
    }

    func prepareForOpen() {
        debounceWorkItem?.cancel()
        closePreview()
        query = ""
        filter = "all"
        reloadNow()
        focusSearchTrigger &+= 1
    }

    func handleWillHide() {
        closePreview()
    }

    func handleExternalClipboardChange() {
        reloadNow()
    }

    func scheduleReload(debounced: Bool) {
        debounceWorkItem?.cancel()
        if !debounced {
            reloadNow()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.reloadNow()
        }
        debounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80), execute: work)
    }

    func reloadNow() {
        debounceWorkItem?.cancel()
        let nextItems = (try? client.listClipboard(query: query, filter: filter, limit: 200)) ?? []
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let built = nextItems.enumerated().map { idx, item in
            Self.makePresentation(for: item, index: idx, nowMs: nowMs)
        }
        rows = built
        if selectedId == nil || !built.contains(where: { $0.id == selectedId }) {
            selectedId = built.first?.id
        }
        if let activePreview = previewRow {
            if let updated = built.first(where: { $0.id == activePreview.id }) {
                previewRow = updated
            } else {
                closePreview()
            }
        }
    }

    func moveSelection(delta: Int) {
        guard !rows.isEmpty else { return }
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
        guard let row = selectedRow else { return }
        paste(item: row.item)
    }

    func pasteAtIndex(_ index: Int) {
        guard index >= 0 && index < rows.count else { return }
        paste(item: rows[index].item)
    }

    func paste(item: ClipItem) {
        closePreview()
        onDismiss(false)
        DispatchQueue.global(qos: .userInitiated).async { [weak client] in
            _ = try? client?.copyClipboardItem(id: item.id, autoPaste: true)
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
        previewRow = row
        previewFullImage = nil
        if row.item.isImage, let path = row.item.image_path ?? row.item.thumbnail_path {
            let targetId = row.id
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let img = NSImage(contentsOfFile: path)
                DispatchQueue.main.async {
                    guard let self, self.previewRow?.id == targetId else { return }
                    self.previewFullImage = img
                }
            }
        }
    }

    func closePreview() {
        previewRow = nil
        previewFullImage = nil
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
        _ = try? client.togglePin(id: item.id)
        reloadNow()
    }

    func deleteSelected() {
        guard let row = selectedRow else { return }
        delete(item: row.item)
    }

    func delete(item: ClipItem) {
        try? client.deleteItem(id: item.id)
        reloadNow()
    }

    func translate(item: ClipItem) {
        guard !item.isImage else { return }
        closePreview()
        onDismiss(false)
        onTranslateText(item.content)
    }

    func clearUnpinned() {
        closePreview()
        try? client.clearUnpinned()
        reloadNow()
    }

    func handleEscape() {
        if previewRow != nil {
            closePreview()
        } else {
            onDismiss(true)
        }
    }

    private var selectedRow: ClipRowPresentation? {
        rows.first(where: { $0.id == selectedId }) ?? rows.first
    }

    // MARK: - Smart Content Classification (computed once per reload, zero work in SwiftUI body)

    private static func makePresentation(for item: ClipItem, index: Int, nowMs: Int64) -> ClipRowPresentation {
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
                relativeTimeEn: enTime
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
            relativeTimeEn: enTime
        )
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
