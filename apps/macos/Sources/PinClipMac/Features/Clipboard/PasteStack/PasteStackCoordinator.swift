import AppKit

/// Owns the sequential Paste Stack floating HUD, temporary paste-next hotkey registration,
/// and serialized background paste execution.
final class PasteStackCoordinator {
    private let client: PinClipClient
    private let themeLocale: ThemeLocaleService
    private let registerNextHotkey: () -> Bool
    private let unregisterNextHotkey: () -> Void
    private let onSummaryChanged: () -> Void

    private var hudController: PasteStackHudController?
    private let queue = DispatchQueue(label: "com.pinclip.app.paste-stack", qos: .userInitiated)
    private var hasHotkey = false
    private var isShuttingDown = false

    private(set) var isActive = false
    private(set) var count = 0

    init(
        client: PinClipClient,
        themeLocale: ThemeLocaleService,
        registerNextHotkey: @escaping () -> Bool,
        unregisterNextHotkey: @escaping () -> Void,
        onSummaryChanged: @escaping () -> Void
    ) {
        self.client = client
        self.themeLocale = themeLocale
        self.registerNextHotkey = registerNextHotkey
        self.unregisterNextHotkey = unregisterNextHotkey
        self.onSummaryChanged = onSummaryChanged
    }

    func toggle() {
        guard !isShuttingDown else { return }
        if let snap = try? client.pasteStackState(), snap.active {
            _ = try? client.pasteStackStop()
        } else {
            _ = try? client.pasteStackStart()
        }
        syncFromCore()
    }

    func syncFromCore() {
        guard !isShuttingDown else { return }
        guard let snap = try? client.pasteStackState() else {
            isActive = false
            count = 0
            closeHud()
            onSummaryChanged()
            return
        }

        isActive = snap.active
        count = snap.count

        if !snap.active {
            closeHud()
            onSummaryChanged()
            return
        }

        if !hasHotkey {
            hasHotkey = registerNextHotkey()
        }

        if let hud = hudController {
            hud.update(snapshot: snap, hasHotkey: hasHotkey)
        } else {
            let hud = PasteStackHudController(
                snapshot: snap,
                locale: themeLocale,
                hasHotkey: hasHotkey,
                callbacks: PasteStackHudController.Callbacks(
                    onPasteNext: { [weak self] in self?.pasteNext() },
                    onSkip: { [weak self] in
                        guard let self, !self.isShuttingDown else { return }
                        _ = try? self.client.pasteStackSkip()
                    },
                    onToggleRecording: { [weak self] in
                        guard let self, !self.isShuttingDown,
                              let current = try? self.client.pasteStackState() else { return }
                        _ = try? self.client.pasteStackSetRecording(!current.recording)
                    },
                    onToggleOrder: { [weak self] in
                        guard let self, !self.isShuttingDown,
                              let current = try? self.client.pasteStackState() else { return }
                        let nextOrder: PasteStackOrder = current.order == .fifo ? .lifo : .fifo
                        _ = try? self.client.pasteStackSetOrder(nextOrder)
                    },
                    onClear: { [weak self] in
                        guard let self, !self.isShuttingDown else { return }
                        _ = try? self.client.pasteStackClear()
                    },
                    onClose: { [weak self] in
                        guard let self, !self.isShuttingDown else { return }
                        _ = try? self.client.pasteStackStop()
                    }
                )
            )
            hudController = hud
            hud.show()
        }
        onSummaryChanged()
    }

    func pasteNext() {
        guard !isShuttingDown else { return }
        let clientRef = client
        queue.async { [weak self] in
            guard let res = try? clientRef.pasteStackPasteNext(autoPaste: true) else { return }
            DispatchQueue.main.async {
                guard let self, !self.isShuttingDown else { return }
                if res.needs_permission {
                    _ = try? clientRef.getPermissions(promptAccessibility: true)
                } else if res.pasted {
                    PinMotion.haptic(.alignment)
                }
            }
        }
    }

    func refreshAppearanceAndLocale() {
        hudController?.refreshAppearanceAndLocale()
    }

    func shutdown() {
        isShuttingDown = true
        isActive = false
        count = 0
        closeHud()
    }

    private func closeHud() {
        hudController?.closeAndCleanup()
        hudController = nil
        if hasHotkey {
            unregisterNextHotkey()
            hasHotkey = false
        }
    }
}
