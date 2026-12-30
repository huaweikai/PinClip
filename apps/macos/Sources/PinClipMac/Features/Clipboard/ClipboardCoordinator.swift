import AppKit

/// Owns the hideable clipboard panel lifecycle, frontmost-app deactivation tracking,
/// and Full Disk Access prompting on denied file pastes.
final class ClipboardCoordinator {
    struct Callbacks {
        let onTranslateText: (String) -> Void
        let onTranslateImage: (String) -> Void
        let onAnnotateImage: (String) -> Void
        let onPinText: (String, Bool) -> Void
        let onPinImage: (String) -> Void
        let onShowHud: (String, String, NSColor) -> Void
        let onRequestMemoryTrim: (TimeInterval) -> Void
    }

    private let client: PinClipClient
    private let themeLocale: ThemeLocaleService
    private let idleTeardownSeconds: TimeInterval
    private let callbacks: Callbacks

    private var controller: ClipboardPanelController?
    private var offeredFullDiskAccess = false
    private var appDeactivationObserver: NSObjectProtocol?
    private var isShuttingDown = false

    var isVisible: Bool { controller?.isVisible == true }

    init(
        client: PinClipClient,
        themeLocale: ThemeLocaleService,
        idleTeardownSeconds: TimeInterval = 20,
        callbacks: Callbacks
    ) {
        self.client = client
        self.themeLocale = themeLocale
        self.idleTeardownSeconds = idleTeardownSeconds
        self.callbacks = callbacks
    }

    func startObservingSourceApps() {
        stopObservingSourceApps()
        appDeactivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self, !self.isShuttingDown,
                  let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let id = app.bundleIdentifier ?? app.localizedName else {
                return
            }
            self.client.noteClipboardAppDeactivation(
                id: id,
                name: app.localizedName ?? id,
                changeCount: NSPasteboard.general.changeCount
            )
        }
    }

    func stopObservingSourceApps() {
        if let observer = appDeactivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appDeactivationObserver = nil
        }
    }

    func toggle() {
        guard !isShuttingDown else { return }
        if let controller, controller.isVisible {
            controller.hide(restoreFocus: true)
            return
        }

        client.captureFrontmostApp()
        if controller == nil {
            controller = ClipboardPanelController(
                client: client,
                locale: themeLocale,
                idleTeardownSeconds: idleTeardownSeconds,
                showFilePasteFailure: { [weak self] failure in
                    self?.handleFilePasteFailure(failure)
                },
                onTranslateText: callbacks.onTranslateText,
                onTranslateImage: callbacks.onTranslateImage,
                onAnnotateImage: callbacks.onAnnotateImage,
                onPinText: callbacks.onPinText,
                onPinImage: callbacks.onPinImage,
                onTeardown: { [weak self] in
                    guard let self else { return }
                    self.controller = nil
                    if !self.isShuttingDown {
                        self.callbacks.onRequestMemoryTrim(0.35)
                    }
                }
            )
        }
        controller?.show()
    }

    func handleClipboardChanged() {
        guard !isShuttingDown else { return }
        if controller?.isVisible == true {
            controller?.notifyClipboardChanged()
        } else {
            // Reclaim temporary Rust RGBA/PNG encoder pages after background image copies
            callbacks.onRequestMemoryTrim(1.0)
        }
    }

    func shutdown() {
        isShuttingDown = true
        stopObservingSourceApps()
        controller?.teardown()
        controller = nil
    }

    private func handleFilePasteFailure(_ failure: FilePasteFailure) {
        guard !isShuttingDown else { return }
        if case .accessDenied = failure, !offeredFullDiskAccess {
            if let controller, controller.isVisible {
                if controller.hide(restoreFocus: false, afterClose: { [weak self] in
                    self?.showFullDiskAccessRequest()
                }) {
                    return
                }
            } else {
                showFullDiskAccessRequest()
                return
            }
        }

        callbacks.onShowHud(
            themeLocale.str(failure.message),
            "exclamationmark.triangle.fill",
            DesignTokens.Theme.Status.danger.dynamic
        )
    }

    private func showFullDiskAccessRequest() {
        guard !isShuttingDown, !offeredFullDiskAccess else { return }
        offeredFullDiskAccess = true
        ThemeLocaleService.activateApp()
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = themeLocale.str(L10n.Settings.permFullDiskTitle)
        alert.informativeText = themeLocale.str(L10n.Clipboard.fileAccessRequestDesc)
        alert.addButton(withTitle: themeLocale.str(L10n.Settings.permFullDiskOpen))
        alert.addButton(withTitle: themeLocale.str(L10n.Common.cancel)).keyEquivalent = "\u{1b}"
        if alert.runModal() == .alertFirstButtonReturn {
            FullDiskAccess.openSystemSettings()
        } else {
            client.restorePreviousApp()
        }
    }
}
