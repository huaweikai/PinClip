import Foundation

protocol SettingsWindowManaging: AnyObject {
    func selectSection(_ section: SettingsSection)
    func show()
    func refreshPlugins()
    func handleHistoryChanged()
    func refreshPluginDebugLogs()
    func close()
}

extension SettingsWindowController: SettingsWindowManaging {
    func selectSection(_ section: SettingsSection) {
        viewModel.selectedSection = section
    }

    func refreshPlugins() {
        viewModel.loadAll()
    }

    func handleHistoryChanged() {
        viewModel.handleHistoryChanged()
    }

    func refreshPluginDebugLogs() {
        viewModel.refreshPluginDebugLogs()
    }
}

/// Owns the single Settings window lifecycle, section routing, and shutdown-safe hotkey suspension.
final class SettingsCoordinator {
    typealias WindowFactory = (
        _ actions: SettingsQuickActions,
        _ onClose: @escaping () -> Void
    ) -> SettingsWindowManaging

    private let baseActions: SettingsQuickActions
    private let onRequestMemoryTrim: () -> Void
    private let makeWindow: WindowFactory

    private var controller: SettingsWindowManaging?
    private var isShuttingDown = false

    var hasActiveWindow: Bool { controller != nil }

    convenience init(
        client: PinClipClient,
        themeLocale: ThemeLocaleService,
        actions: SettingsQuickActions,
        onRequestMemoryTrim: @escaping () -> Void
    ) {
        self.init(
            actions: actions,
            onRequestMemoryTrim: onRequestMemoryTrim,
            makeWindow: { guardedActions, onClose in
                SettingsWindowController(
                    client: client,
                    locale: themeLocale,
                    actions: guardedActions,
                    onClose: onClose
                )
            }
        )
    }

    init(
        actions: SettingsQuickActions,
        onRequestMemoryTrim: @escaping () -> Void,
        makeWindow: @escaping WindowFactory
    ) {
        self.baseActions = actions
        self.onRequestMemoryTrim = onRequestMemoryTrim
        self.makeWindow = makeWindow
    }

    func open(section: SettingsSection? = nil) {
        guard !isShuttingDown else { return }
        if let existing = controller {
            if let section {
                existing.selectSection(section)
            }
            existing.show()
            return
        }

        // Prevent closing the settings window during app shutdown from re-registering global hotkeys.
        let guardedActions = SettingsQuickActions(
            openClipboard: { [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.baseActions.openClipboard()
            },
            openTranslate: { [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.baseActions.openTranslate()
            },
            openTranslateWithText: { [weak self] text in
                guard let self, !self.isShuttingDown else { return }
                self.baseActions.openTranslateWithText(text)
            },
            startScreenshotTranslate: { [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.baseActions.startScreenshotTranslate()
            },
            startScreenshotPin: { [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.baseActions.startScreenshotPin()
            },
            suspendHotKeys: { [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.baseActions.suspendHotKeys()
            },
            resumeHotKeys: { [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.baseActions.resumeHotKeys()
            }
        )

        let created = makeWindow(guardedActions) { [weak self] in
            guard let self else { return }
            self.controller = nil
            if !self.isShuttingDown {
                self.onRequestMemoryTrim()
            }
        }
        if let section {
            created.selectSection(section)
        }
        controller = created
        created.show()
    }

    func refreshPlugins() {
        controller?.refreshPlugins()
    }

    func handleHistoryChanged() {
        controller?.handleHistoryChanged()
    }

    func refreshPluginDebugLogs() {
        controller?.refreshPluginDebugLogs()
    }

    func shutdown() {
        isShuttingDown = true
        controller?.close()
        controller = nil
    }
}
