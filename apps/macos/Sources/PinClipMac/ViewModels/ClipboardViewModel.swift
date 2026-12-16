import Foundation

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
    @Published private(set) var items: [ClipItem] = []
    @Published var selectedId: Int64?
    @Published private(set) var focusSearchTrigger: Int = 0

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
        query = ""
        filter = "all"
        reloadNow()
        focusSearchTrigger &+= 1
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
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(90), execute: work)
    }

    func reloadNow() {
        debounceWorkItem?.cancel()
        let nextItems = (try? client.listClipboard(query: query, filter: filter, limit: 80)) ?? []
        items = nextItems
        if selectedId == nil || !nextItems.contains(where: { $0.id == selectedId }) {
            selectedId = nextItems.first?.id
        }
    }

    func moveSelection(delta: Int) {
        guard !items.isEmpty else { return }
        guard let currentId = selectedId,
              let idx = items.firstIndex(where: { $0.id == currentId }) else {
            selectedId = items.first?.id
            return
        }
        let nextIdx = max(0, min(items.count - 1, idx + delta))
        selectedId = items[nextIdx].id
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
        guard let item = selectedItem else { return }
        paste(item: item)
    }

    func paste(item: ClipItem) {
        onDismiss(false)
        DispatchQueue.global(qos: .userInitiated).async { [weak client] in
            _ = try? client?.copyClipboardItem(id: item.id, autoPaste: true)
        }
    }

    func togglePinSelected() {
        guard let item = selectedItem else { return }
        togglePin(item: item)
    }

    func togglePin(item: ClipItem) {
        _ = try? client.togglePin(id: item.id)
        reloadNow()
    }

    func deleteSelected() {
        guard let item = selectedItem else { return }
        delete(item: item)
    }

    func delete(item: ClipItem) {
        try? client.deleteItem(id: item.id)
        reloadNow()
    }

    func translate(item: ClipItem) {
        guard !item.isImage else { return }
        onDismiss(false)
        onTranslateText(item.content)
    }

    func clearUnpinned() {
        try? client.clearUnpinned()
        reloadNow()
    }

    func dismissAndRestoreFocus() {
        onDismiss(true)
    }

    private var selectedItem: ClipItem? {
        items.first(where: { $0.id == selectedId }) ?? items.first
    }
}
