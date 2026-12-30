import AppKit
import XCTest
@testable import PinClipMac

private final class FakeImagePin: PinImagePanelManaging {
    let id: UUID
    let onClickThroughChanged: (UUID, Bool) -> Void
    let onClose: (UUID) -> Void

    private(set) var startedHidden: Bool?
    private(set) var isHidden: Bool = false
    private(set) var clickThrough: Bool = false
    private(set) var refreshPluginsCount = 0
    private(set) var closeCount = 0

    init(
        id: UUID,
        onClickThroughChanged: @escaping (UUID, Bool) -> Void,
        onClose: @escaping (UUID) -> Void
    ) {
        self.id = id
        self.onClickThroughChanged = onClickThroughChanged
        self.onClose = onClose
    }

    func start(hidden: Bool) {
        startedHidden = hidden
        isHidden = hidden
    }

    func setHidden(_ hidden: Bool) {
        isHidden = hidden
    }

    func setClickThrough(_ enabled: Bool) {
        clickThrough = enabled
    }

    func refreshPlugins() {
        refreshPluginsCount += 1
    }

    func closeAndCleanup() {
        closeCount += 1
        onClose(id)
    }

    func simulateUserToggleClickThrough(_ enabled: Bool) {
        clickThrough = enabled
        onClickThroughChanged(id, enabled)
    }
}

private final class FakeTextPin: PinTextPanelManaging {
    let id: UUID
    let onClose: (UUID) -> Void
    private(set) var startedHidden: Bool?
    private(set) var isHidden = false
    private(set) var clickThrough = false
    private(set) var closeCount = 0

    init(id: UUID, onClose: @escaping (UUID) -> Void) {
        self.id = id
        self.onClose = onClose
    }

    func start(hidden: Bool) {
        startedHidden = hidden
        isHidden = hidden
    }

    func setHidden(_ hidden: Bool) { isHidden = hidden }
    func setClickThrough(_ enabled: Bool) { clickThrough = enabled }
    func closeAndCleanup() {
        closeCount += 1
        onClose(id)
    }
}

private final class FakeEditorWindow: EditorWindowManaging {
    let pngPath: String
    let onClose: () -> Void
    private(set) var showCount = 0
    private(set) var closeCount = 0

    init(pngPath: String, onClose: @escaping () -> Void) {
        self.pngPath = pngPath
        self.onClose = onClose
    }

    func show() { showCount += 1 }

    func closeAndCleanup() {
        closeCount += 1
        try? FileManager.default.removeItem(atPath: pngPath)
        onClose()
    }
}

private final class FakeTranslatePanel: TranslatePanelManaging {
    let onClose: () -> Void
    private(set) var shownTexts: [String] = []
    private(set) var streamUpdates = 0
    private(set) var pluginRefreshes = 0
    private(set) var closeCount = 0

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
    }

    func show(text: String) { shownTexts.append(text) }
    func show(imagePath: String, isOwnedTempFile: Bool) {}
    func refreshPlugins() { pluginRefreshes += 1 }
    func handleStreamUpdated() { streamUpdates += 1 }
    func closeAndCleanup() {
        closeCount += 1
        onClose()
    }
}

private final class FakeSettingsWindow: SettingsWindowManaging {
    let actions: SettingsQuickActions
    let onClose: () -> Void
    private(set) var selectedSections: [SettingsSection] = []
    private(set) var showCount = 0
    var simulateRecordingOnClose = false

    init(actions: SettingsQuickActions, onClose: @escaping () -> Void) {
        self.actions = actions
        self.onClose = onClose
    }

    func selectSection(_ section: SettingsSection) { selectedSections.append(section) }
    func show() { showCount += 1 }
    func refreshPlugins() {}
    func handleHistoryChanged() {}
    func refreshPluginDebugLogs() {}

    func close() {
        if simulateRecordingOnClose {
            actions.resumeHotKeys()
        }
        onClose()
    }
}

final class FeatureCoordinatorsTests: XCTestCase {
    private func makeTempFile(name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinclip_test_\(name)_\(UUID().uuidString).png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: url)
        return url
    }

    func testPinCoordinatorOwnershipOnInitFailureMatchesCallerPolicy() throws {
        let ownedNormalFile = try makeTempFile(name: "normal")
        let scrollRetryFile = try makeTempFile(name: "scroll_retry")
        defer {
            try? FileManager.default.removeItem(at: ownedNormalFile)
            try? FileManager.default.removeItem(at: scrollRetryFile)
        }

        let coordinator = PinCoordinator(
            themeLocale: ThemeLocaleService(),
            onAnnotate: { _, _ in },
            onSummaryChanged: {},
            onShowHud: { _, _, _ in },
            onRequestMemoryTrim: {},
            makeImagePin: { _, _, _, _, _, _, _, _ in nil },
            makeTextPin: { id, _, _, _, onClose in FakeTextPin(id: id, onClose: onClose) }
        )

        // Normal screenshot handoff deletes owned temp file when PinPanelController init fails.
        let normalAccepted = coordinator.acceptImage(
            imagePath: ownedNormalFile.path,
            isOwnedTempFile: true,
            deleteTempFileOnInitFailure: true
        )
        XCTAssertFalse(normalAccepted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownedNormalFile.path))

        // Scroll capture retry handoff preserves temp file on init failure so user can retry.
        let scrollAccepted = coordinator.acceptImage(
            imagePath: scrollRetryFile.path,
            isOwnedTempFile: true,
            deleteTempFileOnInitFailure: false
        )
        XCTAssertFalse(scrollAccepted)
        XCTAssertTrue(FileManager.default.fileExists(atPath: scrollRetryFile.path))
    }

    func testPinCoordinatorHiddenStateAndClickThroughLifecycle() throws {
        let fileA = try makeTempFile(name: "pinA")
        let fileB = try makeTempFile(name: "pinB")
        defer {
            try? FileManager.default.removeItem(at: fileA)
            try? FileManager.default.removeItem(at: fileB)
        }

        var createdPins: [FakeImagePin] = []
        var summaryUpdates = 0
        let coordinator = PinCoordinator(
            themeLocale: ThemeLocaleService(),
            onAnnotate: { _, _ in },
            onSummaryChanged: { summaryUpdates += 1 },
            onShowHud: { _, _, _ in },
            onRequestMemoryTrim: {},
            makeImagePin: { id, _, _, _, _, onClickThroughChanged, _, onClose in
                let fake = FakeImagePin(id: id, onClickThroughChanged: onClickThroughChanged, onClose: onClose)
                createdPins.append(fake)
                return fake
            },
            makeTextPin: { id, _, _, _, onClose in FakeTextPin(id: id, onClose: onClose) }
        )

        XCTAssertTrue(coordinator.acceptImage(imagePath: fileA.path, isOwnedTempFile: false))
        XCTAssertEqual(coordinator.totalCount, 1)
        XCTAssertFalse(coordinator.areHidden)

        // Hide all -> newly opened pin inherits hidden state.
        coordinator.toggleAllVisibility()
        XCTAssertTrue(coordinator.areHidden)
        XCTAssertTrue(createdPins[0].isHidden)

        XCTAssertTrue(coordinator.acceptImage(imagePath: fileB.path, isOwnedTempFile: false))
        XCTAssertEqual(createdPins[1].startedHidden, true)

        // Click-through tracking + bulk unlock
        createdPins[0].simulateUserToggleClickThrough(true)
        XCTAssertEqual(coordinator.clickThroughCount, 1)
        coordinator.unlockAllClickThrough()
        XCTAssertEqual(coordinator.clickThroughCount, 0)
        XCTAssertFalse(createdPins[0].clickThrough)

        // Closing all pins resets `areHidden` back to false.
        createdPins[0].closeAndCleanup()
        XCTAssertTrue(coordinator.areHidden)
        createdPins[1].closeAndCleanup()
        XCTAssertEqual(coordinator.totalCount, 0)
        XCTAssertFalse(coordinator.areHidden)
        XCTAssertGreaterThan(summaryUpdates, 0)
    }

    func testEditorCoordinatorReusesDraftPerPinAndCleansUpOnInitFailure() throws {
        let source = try makeTempFile(name: "editor_src")
        defer { try? FileManager.default.removeItem(at: source) }

        var created: [FakeEditorWindow] = []
        var shouldFailInit = false
        var failedCopyPath: String?

        let coordinator = EditorCoordinator(
            themeLocale: ThemeLocaleService(),
            onPin: { _, _ in },
            onTranslate: { _, _ in },
            onShowHud: { _, _, _ in },
            onRequestMemoryTrim: {},
            makeEditor: { pngPath, _, _, _, onClose in
                if shouldFailInit {
                    failedCopyPath = pngPath
                    return nil
                }
                let editor = FakeEditorWindow(pngPath: pngPath, onClose: onClose)
                created.append(editor)
                return editor
            }
        )

        let pinId = UUID()
        coordinator.openForPin(pinId: pinId, imagePath: source.path)
        XCTAssertEqual(created.count, 1)
        XCTAssertEqual(created[0].showCount, 1)
        XCTAssertNotEqual(created[0].pngPath, source.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: created[0].pngPath))

        // Re-opening for the same pin ID focuses the existing draft instead of creating a second copy.
        coordinator.openForPin(pinId: pinId, imagePath: source.path)
        XCTAssertEqual(created.count, 1)
        XCTAssertEqual(created[0].showCount, 2)

        // Clipboard-origin edit always creates an independent draft without touching source file.
        coordinator.openForClipboardImage(imagePath: source.path)
        XCTAssertEqual(created.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))

        // Failed editor creation cleans up its temporary copy immediately.
        shouldFailInit = true
        coordinator.openForPin(pinId: UUID(), imagePath: source.path)
        XCTAssertNotNil(failedCopyPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedCopyPath!))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))

        coordinator.shutdown()
        XCTAssertEqual(coordinator.activeCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testTranslateCoordinatorInvalidatesStaleSelectionRequestOnNewRequestOrShutdown() {
        var pendingCallbacks: [(String) -> Void] = []
        var createdPanels: [FakeTranslatePanel] = []

        let coordinator = TranslateCoordinator(
            captureFrontmostApp: {},
            fetchSelectedTextAsync: { completion in
                pendingCallbacks.append(completion)
            },
            onPinText: { _, _ in },
            onRequestMemoryTrim: {},
            makePanel: { _, onClose in
                let panel = FakeTranslatePanel(onClose: onClose)
                createdPanels.append(panel)
                return panel
            }
        )

        coordinator.triggerSelectionTranslate()
        coordinator.triggerSelectionTranslate()
        XCTAssertEqual(pendingCallbacks.count, 2)

        // Stale first callback must be ignored.
        pendingCallbacks[0]("stale")
        XCTAssertTrue(createdPanels.isEmpty)

        // Latest callback opens the single panel.
        pendingCallbacks[1]("fresh")
        XCTAssertEqual(createdPanels.count, 1)
        XCTAssertEqual(createdPanels[0].shownTexts, ["fresh"])

        // Stream update while closed must not recreate panel.
        createdPanels[0].closeAndCleanup()
        XCTAssertFalse(coordinator.hasActiveWindow)
        coordinator.handleStreamUpdated()
        XCTAssertEqual(createdPanels.count, 1)

        // Shutdown invalidates any in-flight selection callback.
        coordinator.triggerSelectionTranslate()
        coordinator.shutdown()
        pendingCallbacks.last?("after-shutdown")
        XCTAssertFalse(coordinator.hasActiveWindow)
        XCTAssertEqual(createdPanels.count, 1)
    }

    func testSettingsCoordinatorBlocksHotkeyResumeDuringShutdown() {
        var resumeCount = 0
        var createdWindow: FakeSettingsWindow?

        let coordinator = SettingsCoordinator(
            actions: SettingsQuickActions(
                openClipboard: {},
                openTranslate: {},
                openTranslateWithText: { _ in },
                startScreenshotTranslate: {},
                startScreenshotPin: {},
                suspendHotKeys: {},
                resumeHotKeys: { resumeCount += 1 }
            ),
            onRequestMemoryTrim: {},
            makeWindow: { actions, onClose in
                let win = FakeSettingsWindow(actions: actions, onClose: onClose)
                createdWindow = win
                return win
            }
        )

        coordinator.open(section: .shortcuts)
        XCTAssertEqual(createdWindow?.selectedSections, [.shortcuts])
        XCTAssertEqual(createdWindow?.showCount, 1)

        // Simulate closing while shortcut recording is active during app shutdown:
        // resumeHotKeys must be suppressed so shutdown never re-registers global hotkeys.
        createdWindow?.simulateRecordingOnClose = true
        coordinator.shutdown()
        XCTAssertEqual(resumeCount, 0)
        XCTAssertFalse(coordinator.hasActiveWindow)
    }

    func testMemoryTrimSchedulerCancelsAndSuppressesAfterStop() {
        let expectation = XCTestExpectation(description: "no trim after stop")
        expectation.isInverted = true

        var trimCount = 0
        let scheduler = MemoryTrimScheduler(queue: .main) {
            trimCount += 1
            expectation.fulfill()
        }

        scheduler.schedule(delay: 0.02)
        XCTAssertTrue(scheduler.hasPendingTrim)
        scheduler.stop()
        XCTAssertFalse(scheduler.hasPendingTrim)

        scheduler.schedule(delay: 0.01)
        XCTAssertFalse(scheduler.hasPendingTrim)

        wait(for: [expectation], timeout: 0.08)
        XCTAssertEqual(trimCount, 0)
    }
}
