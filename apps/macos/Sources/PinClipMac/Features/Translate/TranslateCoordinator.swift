import Foundation

protocol TranslatePanelManaging: AnyObject {
    func show(text: String)
    func show(imagePath: String, isOwnedTempFile: Bool)
    func refreshPlugins()
    func handleStreamUpdated()
    func closeAndCleanup()
}

extension TranslatePanelController: TranslatePanelManaging {
    func refreshPlugins() {
        viewModel.refreshPlugins()
    }

    func handleStreamUpdated() {
        viewModel.handleStreamUpdated()
    }
}

/// Owns the single reusable Translate panel, target-app capture, and selection-translate
/// request invalidation so stale callbacks never reopen a closed window or clobber newer requests.
final class TranslateCoordinator {
    typealias PanelFactory = (
        _ onPinText: @escaping (String, Bool) -> Void,
        _ onClose: @escaping () -> Void
    ) -> TranslatePanelManaging

    private let captureFrontmostApp: () -> Void
    private let fetchSelectedTextAsync: (@escaping (String) -> Void) -> Void
    private let onPinText: (String, Bool) -> Void
    private let onRequestMemoryTrim: () -> Void
    private let makePanel: PanelFactory

    private var controller: TranslatePanelManaging?
    private var selectionRequestId: UUID?
    private var isShuttingDown = false

    var hasActiveWindow: Bool { controller != nil }

    convenience init(
        client: PinClipClient,
        themeLocale: ThemeLocaleService,
        onPinText: @escaping (String, Bool) -> Void,
        onRequestMemoryTrim: @escaping () -> Void
    ) {
        self.init(
            captureFrontmostApp: { client.captureFrontmostApp() },
            fetchSelectedTextAsync: { completion in
                DispatchQueue.global(qos: .userInitiated).async {
                    let selected = client.captureSelectedText() ?? ""
                    DispatchQueue.main.async {
                        completion(selected)
                    }
                }
            },
            onPinText: onPinText,
            onRequestMemoryTrim: onRequestMemoryTrim,
            makePanel: { onPinText, onClose in
                TranslatePanelController(
                    client: client,
                    locale: themeLocale,
                    onPinText: onPinText,
                    onClose: onClose
                )
            }
        )
    }

    init(
        captureFrontmostApp: @escaping () -> Void,
        fetchSelectedTextAsync: @escaping (@escaping (String) -> Void) -> Void,
        onPinText: @escaping (String, Bool) -> Void,
        onRequestMemoryTrim: @escaping () -> Void,
        makePanel: @escaping PanelFactory
    ) {
        self.captureFrontmostApp = captureFrontmostApp
        self.fetchSelectedTextAsync = fetchSelectedTextAsync
        self.onPinText = onPinText
        self.onRequestMemoryTrim = onRequestMemoryTrim
        self.makePanel = makePanel
    }

    func openEmpty() {
        open(text: "")
    }

    func open(text: String) {
        guard !isShuttingDown else { return }
        selectionRequestId = nil
        captureFrontmostApp()
        ensureController().show(text: text)
    }

    func open(imagePath: String, isOwnedTempFile: Bool) {
        guard !isShuttingDown else { return }
        selectionRequestId = nil
        ensureController().show(imagePath: imagePath, isOwnedTempFile: isOwnedTempFile)
    }

    func triggerSelectionTranslate() {
        guard !isShuttingDown else { return }
        captureFrontmostApp()
        let requestId = UUID()
        selectionRequestId = requestId
        fetchSelectedTextAsync { [weak self] selected in
            guard let self, !self.isShuttingDown, self.selectionRequestId == requestId else {
                return
            }
            self.selectionRequestId = nil
            self.ensureController().show(text: selected)
        }
    }

    func refreshPlugins() {
        controller?.refreshPlugins()
    }

    func handleStreamUpdated() {
        guard !isShuttingDown else { return }
        controller?.handleStreamUpdated()
    }

    func shutdown() {
        isShuttingDown = true
        selectionRequestId = nil
        controller?.closeAndCleanup()
        controller = nil
    }

    private func ensureController() -> TranslatePanelManaging {
        if let existing = controller {
            return existing
        }
        let created = makePanel(onPinText) { [weak self] in
            guard let self else { return }
            self.selectionRequestId = nil
            self.controller = nil
            if !self.isShuttingDown {
                self.onRequestMemoryTrim()
            }
        }
        controller = created
        return created
    }
}
