import AppKit

/// Composition root assembling application services, feature coordinators, global hotkeys,
/// core event routing, and deterministic startup/shutdown order.
final class AppCoordinator: NSObject {
    private static let clipboardIdleTeardownSeconds: TimeInterval = 20

    private let singleInstanceGuard = SingleInstanceGuard()
    private let themeLocale = ThemeLocaleService()
    private let autoBackupScheduler = AutoBackupScheduler()
    private let hudPresenter = TransientHUDPresenter()

    private var client: PinClipClient!
    private var hotKeyManager: HotKeyManager!
    private var memoryTrimScheduler: MemoryTrimScheduler!
    private var menuController: AppMenuController!

    private var clipboardCoordinator: ClipboardCoordinator!
    private var pasteStackCoordinator: PasteStackCoordinator!
    private var pinsCoordinator: PinCoordinator!
    private var editorCoordinator: EditorCoordinator!
    private var translateCoordinator: TranslateCoordinator!
    private var settingsCoordinator: SettingsCoordinator!
    private var captureCoordinator: CaptureCoordinator!

    private var currentShortcuts = ShortcutConfig()
    private var isShuttingDown = false

    func start() {
        URLCache.shared.memoryCapacity = 0
        URLCache.shared.diskCapacity = 0

        do {
            #if DEBUG
            let debugDataDir = DebugBootstrap.prepareDataDir()
            client = try PinClipClient(dataDir: debugDataDir)
            #else
            client = try PinClipClient()
            #endif
        } catch {
            let alert = NSAlert()
            alert.messageText = "PinClip 启动失败"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        if let dataDir = try? client.getDataDir() {
            let acquired = singleInstanceGuard.acquireOrWakeExisting(dataDir: dataDir) { [weak self] in
                self?.openSettings()
            }
            if !acquired {
                NSApp.terminate(nil)
                return
            }
        }

        if let settings = try? client.getAppSettings() {
            themeLocale.apply(settings: settings)
        }

        memoryTrimScheduler = MemoryTrimScheduler { [weak self] in
            MemoryTrimScheduler.performStandardTrim(client: self?.client)
        }

        hotKeyManager = HotKeyManager { [weak self] action in
            self?.handleHotKey(action)
        }
        if let shortcuts = try? client.getShortcuts() {
            currentShortcuts = shortcuts
            _ = hotKeyManager.apply(config: shortcuts)
        }

        setupFeatureCoordinators()
        setupMenus()

        client.onEvent = { [weak self] event in
            self?.handleCoreEvent(event)
        }

        clipboardCoordinator.startObservingSourceApps()
        client.startClipboardWatcher()

        let clientRef = client!
        autoBackupScheduler.start {
            _ = try? clientRef.autoBackupTick()
        }

        #if DEBUG
        openSettings()
        #else
        memoryTrimScheduler.schedule(delay: 2.0)
        #endif
    }

    func openSettings(section: SettingsSection? = nil) {
        guard !isShuttingDown else { return }
        settingsCoordinator?.open(section: section)
    }

    func shutdown() {
        guard !isShuttingDown else { return }
        isShuttingDown = true

        // Stop event delivery, timers, and transient UI first so close callbacks cannot
        // re-schedule trims, reopen windows, or re-register hotkeys.
        client?.onEvent = nil
        autoBackupScheduler.stop()
        memoryTrimScheduler?.stop()
        hudPresenter.dismiss()

        captureCoordinator?.shutdown()
        pasteStackCoordinator?.shutdown()
        clipboardCoordinator?.shutdown()
        translateCoordinator?.shutdown()
        settingsCoordinator?.shutdown()
        editorCoordinator?.shutdown()
        pinsCoordinator?.shutdown()

        hotKeyManager?.unregisterAll()
        ThumbnailCache.shared.clearAll()
        client?.shutdown()
    }

    // MARK: - Wiring

    private func setupFeatureCoordinators() {
        translateCoordinator = TranslateCoordinator(
            client: client,
            themeLocale: themeLocale,
            onPinText: { [weak self] text, isCode in
                self?.pinsCoordinator?.openTextPin(text: text, isCode: isCode)
            },
            onRequestMemoryTrim: { [weak self] in
                self?.memoryTrimScheduler?.schedule()
            }
        )

        editorCoordinator = EditorCoordinator(
            client: client,
            themeLocale: themeLocale,
            onPin: { [weak self] pinnedPath, owns in
                self?.pinsCoordinator?.acceptImage(imagePath: pinnedPath, isOwnedTempFile: owns)
            },
            onTranslate: { [weak self] transPath, owns in
                self?.pinsCoordinator?.acceptImage(
                    imagePath: transPath,
                    isOwnedTempFile: owns,
                    initialMode: .translate
                )
            },
            onShowHud: { [weak self] text, symbol, tint in
                self?.hudPresenter.showOnCursorScreen(text: text, symbol: symbol, tint: tint)
            },
            onRequestMemoryTrim: { [weak self] in
                self?.memoryTrimScheduler?.schedule()
            }
        )

        pinsCoordinator = PinCoordinator(
            client: client,
            themeLocale: themeLocale,
            onAnnotate: { [weak self] pinId, sourcePath in
                self?.editorCoordinator?.openForPin(pinId: pinId, imagePath: sourcePath)
            },
            onSummaryChanged: { [weak self] in
                self?.refreshStatusMenu()
            },
            onShowHud: { [weak self] text, symbol, tint in
                self?.hudPresenter.showOnCursorScreen(text: text, symbol: symbol, tint: tint)
            },
            onRequestMemoryTrim: { [weak self] in
                self?.memoryTrimScheduler?.schedule()
            }
        )

        clipboardCoordinator = ClipboardCoordinator(
            client: client,
            themeLocale: themeLocale,
            idleTeardownSeconds: Self.clipboardIdleTeardownSeconds,
            callbacks: ClipboardCoordinator.Callbacks(
                onTranslateText: { [weak self] text in
                    self?.translateCoordinator?.open(text: text)
                },
                onTranslateImage: { [weak self] path in
                    self?.pinsCoordinator?.openClipboardImageTranslation(imagePath: path)
                },
                onAnnotateImage: { [weak self] path in
                    self?.editorCoordinator?.openForClipboardImage(imagePath: path)
                },
                onPinText: { [weak self] text, isCode in
                    self?.pinsCoordinator?.openTextPin(text: text, isCode: isCode)
                },
                onPinImage: { [weak self] path in
                    self?.pinsCoordinator?.acceptImage(imagePath: path, isOwnedTempFile: true)
                },
                onShowHud: { [weak self] text, symbol, tint in
                    self?.hudPresenter.showOnCursorScreen(text: text, symbol: symbol, tint: tint)
                },
                onRequestMemoryTrim: { [weak self] delay in
                    self?.memoryTrimScheduler?.schedule(delay: delay)
                }
            )
        )

        pasteStackCoordinator = PasteStackCoordinator(
            client: client,
            themeLocale: themeLocale,
            registerNextHotkey: { [weak self] in
                guard let self, !self.isShuttingDown else { return false }
                return self.hotKeyManager?.registerPasteStackNext() ?? false
            },
            unregisterNextHotkey: { [weak self] in
                self?.hotKeyManager?.unregisterPasteStackNext()
            },
            onSummaryChanged: { [weak self] in
                self?.refreshStatusMenu()
            }
        )

        captureCoordinator = CaptureCoordinator(
            client: client,
            themeLocale: themeLocale,
            callbacks: CaptureCoordinator.Callbacks(
                registerDelayCancelHotkey: { [weak self] in
                    guard let self, !self.isShuttingDown else { return false }
                    return self.hotKeyManager?.registerDelayCancel() ?? false
                },
                unregisterDelayCancelHotkey: { [weak self] in
                    self?.hotKeyManager?.unregisterDelayCancel()
                },
                onAcceptPinImage: { [weak self] path, owns, anchorRect, mode, deleteOnFailure in
                    guard let self, !self.isShuttingDown else {
                        if owns && deleteOnFailure {
                            try? FileManager.default.removeItem(atPath: path)
                        }
                        return false
                    }
                    return self.pinsCoordinator?.acceptImage(
                        imagePath: path,
                        isOwnedTempFile: owns,
                        anchorScreenRect: anchorRect,
                        initialMode: mode,
                        deleteTempFileOnInitFailure: deleteOnFailure
                    ) ?? false
                },
                onShowHud: { [weak self] text, symbol, tint, screenFrame in
                    self?.hudPresenter.show(text: text, symbol: symbol, tint: tint, screenFrame: screenFrame)
                },
                onSummaryChanged: { [weak self] in
                    self?.refreshStatusMenu()
                },
                onRequestMemoryTrim: { [weak self] delay in
                    self?.memoryTrimScheduler?.schedule(delay: delay)
                }
            )
        )

        let settingsActions = SettingsQuickActions(
            openClipboard: { [weak self] in self?.clipboardCoordinator?.toggle() },
            openTranslate: { [weak self] in self?.translateCoordinator?.openEmpty() },
            openTranslateWithText: { [weak self] text in self?.translateCoordinator?.open(text: text) },
            startScreenshotTranslate: { [weak self] in self?.captureCoordinator?.triggerScreenshot(mode: .translate) },
            startScreenshotPin: { [weak self] in self?.captureCoordinator?.triggerScreenshot(mode: .annotate) },
            suspendHotKeys: { [weak self] in self?.hotKeyManager?.suspend() },
            resumeHotKeys: { [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.hotKeyManager?.resume()
            }
        )
        settingsCoordinator = SettingsCoordinator(
            client: client,
            themeLocale: themeLocale,
            actions: settingsActions,
            onRequestMemoryTrim: { [weak self] in
                self?.memoryTrimScheduler?.schedule()
            }
        )
    }

    private func setupMenus() {
        menuController = AppMenuController(
            themeLocale: themeLocale,
            actions: AppMenuActions(
                onClipboard: { [weak self] in self?.clipboardCoordinator?.toggle() },
                onTogglePasteStack: { [weak self] in self?.pasteStackCoordinator?.toggle() },
                onUnlockPinPassthrough: { [weak self] in self?.pinsCoordinator?.unlockAllClickThrough() },
                onToggleAllPins: { [weak self] in self?.pinsCoordinator?.toggleAllVisibility() },
                onPinClipboard: { [weak self] in self?.pinsCoordinator?.pinCurrentClipboard() },
                onTranslate: { [weak self] in self?.translateCoordinator?.openEmpty() },
                onScreenshotTranslate: { [weak self] in self?.captureCoordinator?.triggerScreenshot(mode: .translate) },
                onScreenshotOcr: { [weak self] in self?.captureCoordinator?.triggerScreenshot(mode: .silentOcr) },
                onScreenshotPin: { [weak self] in self?.captureCoordinator?.triggerScreenshot(mode: .annotate) },
                onRepeatLastCapture: { [weak self] in
                    self?.captureCoordinator?.triggerScreenshot(mode: .annotate, useLastRegion: true)
                },
                onDelayCapture3s: { [weak self] in self?.captureCoordinator?.startDelayCapture(seconds: 3, mode: .annotate) },
                onDelayCapture5s: { [weak self] in self?.captureCoordinator?.startDelayCapture(seconds: 5, mode: .annotate) },
                onSettings: { [weak self] in self?.openSettings() },
                onAbout: { [weak self] in self?.openSettings(section: .about) },
                onQuit: { NSApp.terminate(nil) }
            )
        )
        menuController.setupMainMenu()
        menuController.setupStatusBar()
        refreshStatusMenu()
    }

    private func refreshStatusMenu() {
        guard !isShuttingDown, let menuController else { return }
        let summary = AppMenuSummary(
            shortcuts: currentShortcuts,
            totalPins: pinsCoordinator?.totalCount ?? 0,
            clickThroughPinCount: pinsCoordinator?.clickThroughCount ?? 0,
            arePinsHidden: pinsCoordinator?.areHidden ?? false,
            pasteStackActive: pasteStackCoordinator?.isActive ?? false,
            pasteStackCount: pasteStackCoordinator?.count ?? 0,
            hasLastCaptureRegion: captureCoordinator?.hasLastRegion ?? false
        )
        menuController.refreshStatusMenu(summary: summary)
    }

    // MARK: - Core Events & Hotkeys

    private func handleCoreEvent(_ event: PinClipCoreEvent) {
        guard !isShuttingDown else { return }
        switch event {
        case .clipboardChanged:
            menuController?.nodStatusBarIcon()
            clipboardCoordinator?.handleClipboardChanged()
        case .pasteStackChanged:
            pasteStackCoordinator?.syncFromCore()
        case .pluginsChanged:
            translateCoordinator?.refreshPlugins()
            settingsCoordinator?.refreshPlugins()
            pinsCoordinator?.refreshPlugins()
        case .historyChanged:
            settingsCoordinator?.handleHistoryChanged()
        case .pluginDebugLogChanged:
            settingsCoordinator?.refreshPluginDebugLogs()
        case .translateStreamUpdated:
            translateCoordinator?.handleStreamUpdated()
        case .shortcutsChanged:
            if let shortcuts = try? client.getShortcuts() {
                currentShortcuts = shortcuts
                _ = hotKeyManager.apply(config: shortcuts)
            }
            refreshStatusMenu()
        case .languageChanged:
            if let settings = try? client.getAppSettings() {
                themeLocale.apply(settings: settings)
            }
            pasteStackCoordinator?.refreshAppearanceAndLocale()
            refreshStatusMenu()
        case .themeChanged, .motionChanged, .pinGlowChanged, .privacyAvatarsChanged:
            if let settings = try? client.getAppSettings() {
                themeLocale.apply(settings: settings)
            }
            pasteStackCoordinator?.refreshAppearanceAndLocale()
        }
    }

    private func handleHotKey(_ action: MacHotKeyAction) {
        guard !isShuttingDown else { return }
        switch action {
        case .clipboard:
            clipboardCoordinator?.toggle()
        case .translate:
            translateCoordinator?.triggerSelectionTranslate()
        case .screenshotAnnotate:
            captureCoordinator?.triggerScreenshot(mode: .annotate)
        case .pinClipboard:
            pinsCoordinator?.pinCurrentClipboard()
        case .cancelDelayCapture:
            captureCoordinator?.cancelDelayCapture()
        case .pasteStackNext:
            pasteStackCoordinator?.pasteNext()
        }
    }
}
