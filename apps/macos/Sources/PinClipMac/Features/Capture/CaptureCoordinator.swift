import AppKit

/// Owns screenshot capture sessions: delay countdown, display freeze, selection overlay,
/// region recording, scroll capture exclusivity, last-region memory, and one-shot recognition.
final class CaptureCoordinator {
    struct Callbacks {
        let registerDelayCancelHotkey: () -> Bool
        let unregisterDelayCancelHotkey: () -> Void
        let onAcceptPinImage: (
            _ imagePath: String,
            _ isOwnedTempFile: Bool,
            _ anchorScreenRect: NSRect?,
            _ initialMode: PinInitialMode,
            _ deleteTempFileOnInitFailure: Bool
        ) -> Bool
        let onShowHud: (_ text: String, _ symbol: String, _ tint: NSColor, _ screenFrame: NSRect) -> Void
        let onSummaryChanged: () -> Void
        let onRequestMemoryTrim: (_ delay: TimeInterval) -> Void
    }

    private let client: PinClipClient
    private let themeLocale: ThemeLocaleService
    private let callbacks: Callbacks
    private let recognition: CaptureRecognition

    private var screenshotController: ScreenshotOverlayController?
    private var delayCaptureController: DelayCaptureCountdownController?
    private var lastCaptureRegion: SavedCaptureRegion?
    private var recordRegionController: RecordRegionController?
    private var scrollCaptureController: ScrollCaptureController?
    private var pendingScreenshot: UUID?
    private var isShuttingDown = false

    var hasLastRegion: Bool { lastCaptureRegion != nil }

    init(
        client: PinClipClient,
        themeLocale: ThemeLocaleService,
        callbacks: Callbacks
    ) {
        self.client = client
        self.themeLocale = themeLocale
        self.callbacks = callbacks
        self.recognition = CaptureRecognition(
            client: client,
            themeLocale: themeLocale,
            onShowHud: callbacks.onShowHud,
            onRequestMemoryTrim: callbacks.onRequestMemoryTrim
        )
    }

    func startDelayCapture(seconds: Int, mode: ScreenshotCaptureMode) {
        guard !isShuttingDown else { return }
        cancelDelayCapture()
        pendingScreenshot = nil
        if let active = screenshotController {
            active.closeAndCleanup()
            screenshotController = nil
        }

        let perms = try? client.getPermissions(promptAccessibility: false, promptScreen: false)
        if let perms, !perms.screen_recording {
            _ = try? client.getPermissions(promptAccessibility: false, promptScreen: true)
            showScreenRecordingPermissionAlert()
            return
        }

        let countdown = DelayCaptureCountdownController(
            seconds: seconds,
            locale: themeLocale,
            canCancelWithEscape: callbacks.registerDelayCancelHotkey(),
            onFire: { [weak self] in
                self?.clearDelayCapture()
                self?.triggerScreenshot(mode: mode)
            },
            onCancel: { [weak self] in
                self?.clearDelayCapture()
            }
        )
        delayCaptureController = countdown
        countdown.start()
    }

    func cancelDelayCapture() {
        delayCaptureController?.cancel()
        clearDelayCapture()
    }

    func triggerScreenshot(mode: ScreenshotCaptureMode, useLastRegion: Bool = false) {
        guard !isShuttingDown, pendingScreenshot == nil else { return }

        if delayCaptureController != nil {
            cancelDelayCapture()
            return
        }

        // Toggle off if overlay is already active
        if let active = screenshotController {
            active.closeAndCleanup()
            screenshotController = nil
            return
        }
        if let rec = recordRegionController {
            guard !rec.isTransitioning else { return }
            rec.closeAndCleanup()
            recordRegionController = nil
            return
        }
        if let scroll = scrollCaptureController {
            if scroll.isExportLocked {
                // Do not interrupt an in-flight finish or pending retry export (UI-05).
                return
            }
            scroll.closeAndCleanup()
            scrollCaptureController = nil
            return
        }

        // Verify Screen Recording permission before freezing via ScreenCaptureKit
        let perms = try? client.getPermissions(promptAccessibility: false, promptScreen: false)
        if let perms, !perms.screen_recording {
            _ = try? client.getPermissions(promptAccessibility: false, promptScreen: true)
            showScreenRecordingPermissionAlert()
            return
        }

        let request = UUID()
        pendingScreenshot = request
        let preferredDisplayID = useLastRegion ? lastCaptureRegion?.displayID : nil
        ScreenFreezeCapture.captureDisplay(preferredDisplayID: preferredDisplayID) { [weak self] snapshot in
            guard let self, !self.isShuttingDown, self.pendingScreenshot == request else { return }
            self.pendingScreenshot = nil
            guard let snapshot else {
                self.showScreenRecordingPermissionAlert()
                return
            }

            let matchedLast = CaptureRegionMath.resolve(
                saved: self.lastCaptureRegion,
                forDisplay: snapshot.displayID,
                screenSize: snapshot.screen.frame.size
            )
            let controller = ScreenshotOverlayController(
                snapshot: snapshot,
                isChinese: self.themeLocale.isChinese,
                captureMode: mode,
                lastRegion: matchedLast,
                initialSelection: useLastRegion ? matchedLast : nil,
                client: self.client,
                onAction: { [weak self] action in
                    self?.handleScreenshotAction(action, snapshot: snapshot, mode: mode)
                },
                onClose: { [weak self] in
                    guard let self else { return }
                    self.screenshotController = nil
                    if !self.isShuttingDown {
                        self.callbacks.onRequestMemoryTrim(0.25)
                    }
                }
            )
            self.screenshotController = controller
            controller.show()
        }
    }

    func shutdown() {
        isShuttingDown = true
        pendingScreenshot = nil
        recognition.cancelAll()
        cancelDelayCapture()
        screenshotController?.closeAndCleanup()
        screenshotController = nil
        recordRegionController?.closeAndCleanup()
        recordRegionController = nil
        scrollCaptureController?.closeAndCleanup(force: true)
        scrollCaptureController = nil
    }

    private func clearDelayCapture() {
        delayCaptureController = nil
        callbacks.unregisterDelayCancelHotkey()
    }

    private func recordLastCaptureRegion(snapshot: FrozenScreenSnapshot, rect: CGRect) {
        guard let normalized = CaptureRegionMath.normalize(localRect: rect, in: snapshot.screen.frame.size) else {
            return
        }
        let wasNil = (lastCaptureRegion == nil)
        lastCaptureRegion = SavedCaptureRegion(displayID: snapshot.displayID, normalizedRect: normalized)
        if wasNil && !isShuttingDown {
            callbacks.onSummaryChanged()
        }
    }

    private func handleScreenshotAction(
        _ action: ScreenshotOverlayAction,
        snapshot: FrozenScreenSnapshot,
        mode: ScreenshotCaptureMode
    ) {
        let screenFrame = snapshot.screen.frame

        // Tear down frozen overlay immediately so the large CGImage is freed as soon as we finish cropping
        let activeOverlay = screenshotController
        screenshotController = nil
        activeOverlay?.closeAndCleanup()

        guard !isShuttingDown else { return }

        switch action {
        case .cancel:
            callbacks.onRequestMemoryTrim(0.25)
            return

        case .delayCapture(let seconds):
            startDelayCapture(seconds: seconds, mode: mode)
            return

        case .copyColor(let hex):
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(hex, forType: .string)
            callbacks.onRequestMemoryTrim(0.25)
            return

        case .copyMeasurement(let text):
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            PinMotion.haptic(.generic)
            callbacks.onShowHud(
                "\(themeLocale.str(L10n.Capture.rulerCopied)): \(text)",
                "checkmark.circle.fill",
                DesignTokens.Theme.Status.success.dynamic,
                screenFrame
            )
            callbacks.onRequestMemoryTrim(0.25)
            return

        case .pin(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = CaptureExport.exportPNG(from: snapshot, payload: payload, action: .pin) else { return }
            let appKitRect = CaptureRegionMath.localOverlayToAppKitScreen(localRect: payload.rect, screenFrame: screenFrame)
            _ = callbacks.onAcceptPinImage(path, true, appKitRect, .pin, true)

        case .qr(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = CaptureExport.exportPNG(from: snapshot, payload: payload, action: .qr) else { return }
            recognition.recognizeQR(tempImagePath: path, screenFrame: screenFrame)

        case .ocr(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = CaptureExport.exportPNG(from: snapshot, payload: payload, action: .ocr) else { return }
            let appKitRect = CaptureRegionMath.localOverlayToAppKitScreen(localRect: payload.rect, screenFrame: screenFrame)
            _ = callbacks.onAcceptPinImage(path, true, appKitRect, .ocr, true)

        case .ocrCopy(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = CaptureExport.exportPNG(from: snapshot, payload: payload, action: .ocrCopy) else { return }
            recognition.recognizeSilentOCR(tempImagePath: path, screenFrame: screenFrame)

        case .ocrTable(let payload, let format):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = CaptureExport.exportPNG(from: snapshot, payload: payload, action: .ocrTable) else { return }
            recognition.recognizeTableOCR(tempImagePath: path, format: format, screenFrame: screenFrame)

        case .translate(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = CaptureExport.exportPNG(from: snapshot, payload: payload, action: .translate) else { return }
            let appKitRect = CaptureRegionMath.localOverlayToAppKitScreen(localRect: payload.rect, screenFrame: screenFrame)
            _ = callbacks.onAcceptPinImage(path, true, appKitRect, .translate, true)

        case .record(let localRect):
            recordLastCaptureRegion(snapshot: snapshot, rect: localRect)
            let appKitRect = CaptureRegionMath.localOverlayToAppKitScreen(localRect: localRect, screenFrame: screenFrame)
            let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
            let quartzRect = CaptureRegionMath.appKitToQuartz(appKitRect: appKitRect, primaryScreenHeight: primaryHeight)
            let scale = max(snapshot.screen.backingScaleFactor, 1.0)
            let controller = RecordRegionController(
                client: client,
                locale: themeLocale,
                screenFrame: screenFrame,
                appKitRect: appKitRect,
                quartzRect: quartzRect,
                backingScale: scale,
                onFinished: { [weak self] result, targetScreenFrame in
                    guard let self, !self.isShuttingDown else { return }
                    let name = URL(fileURLWithPath: result.path).lastPathComponent
                    self.callbacks.onShowHud(
                        "\(self.themeLocale.str(L10n.Record.savedPrefix))\(name)",
                        "checkmark.circle.fill",
                        DesignTokens.Theme.Status.success.dynamic,
                        targetScreenFrame
                    )
                    self.callbacks.onRequestMemoryTrim(0.35)
                },
                onFailed: { [weak self] msg, targetScreenFrame in
                    guard let self, !self.isShuttingDown else { return }
                    let text = msg.isEmpty ? self.themeLocale.str(L10n.Record.failed) : msg
                    self.callbacks.onShowHud(
                        text,
                        "exclamationmark.triangle.fill",
                        DesignTokens.Theme.Status.danger.dynamic,
                        targetScreenFrame
                    )
                    self.callbacks.onRequestMemoryTrim(0.35)
                },
                onClose: { [weak self] in
                    self?.recordRegionController = nil
                }
            )
            recordRegionController = controller
            controller.show()

        case .scroll(let localRect):
            recordLastCaptureRegion(snapshot: snapshot, rect: localRect)
            if scrollCaptureController?.isExportLocked == true { return }
            let appKitRect = CaptureRegionMath.localOverlayToAppKitScreen(localRect: localRect, screenFrame: screenFrame)
            let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
            let quartzRect = CaptureRegionMath.appKitToQuartz(appKitRect: appKitRect, primaryScreenHeight: primaryHeight)
            let scale = max(snapshot.screen.backingScaleFactor, 1.0)
            let exporter = MacAppScrollExporter(
                client: client,
                isChinese: themeLocale.isChinese,
                onPin: { [weak self] path in
                    guard let self, !self.isShuttingDown else { return false }
                    return self.callbacks.onAcceptPinImage(path, true, nil, .pin, false)
                }
            )
            let controller = ScrollCaptureController(
                client: client,
                exporter: exporter,
                locale: themeLocale,
                displayID: snapshot.displayID,
                screenFrame: screenFrame,
                appKitRect: appKitRect,
                quartzRect: quartzRect,
                backingScale: scale,
                onExportSucceededToast: { [weak self] msg, targetScreenFrame in
                    guard let self, !self.isShuttingDown else { return }
                    self.callbacks.onShowHud(
                        msg,
                        PinClipIcons.scrollReady,
                        DesignTokens.Theme.Status.success.dynamic,
                        targetScreenFrame
                    )
                    self.callbacks.onRequestMemoryTrim(0.35)
                },
                onNoticeToast: { [weak self] msg, targetScreenFrame in
                    guard let self, !self.isShuttingDown else { return }
                    self.callbacks.onShowHud(
                        msg,
                        PinClipIcons.scrollWarning,
                        DesignTokens.Theme.Status.warning.dynamic,
                        targetScreenFrame
                    )
                },
                onClose: { [weak self] in
                    guard let self else { return }
                    self.scrollCaptureController = nil
                    if !self.isShuttingDown {
                        self.callbacks.onRequestMemoryTrim(0.35)
                    }
                }
            )
            scrollCaptureController = controller
            controller.show()

        case .copy(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = CaptureExport.exportPNG(from: snapshot, payload: payload, action: .copy) else { return }
            defer {
                try? FileManager.default.removeItem(atPath: path)
                callbacks.onRequestMemoryTrim(0.35)
            }
            try? client.copyImageFileToClipboard(path)

        case .save(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = CaptureExport.exportPNG(from: snapshot, payload: payload, action: .save) else { return }
            defer {
                try? FileManager.default.removeItem(atPath: path)
                callbacks.onRequestMemoryTrim(0.35)
            }
            _ = try? client.saveImageFileToDesktop(path)
        }
    }

    private func showScreenRecordingPermissionAlert() {
        ThemeLocaleService.activateApp()
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = themeLocale.str(L10n.Capture.permissionTitle)
        alert.informativeText = themeLocale.str(L10n.Capture.permissionDesc)
        alert.addButton(withTitle: themeLocale.str(L10n.Common.open))
        alert.addButton(withTitle: themeLocale.str(L10n.Common.cancel))
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
