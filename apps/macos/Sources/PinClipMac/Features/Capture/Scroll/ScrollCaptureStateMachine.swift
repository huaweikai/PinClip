import Foundation

enum ScrollFinishAction: Equatable {
    case copy
    case save
    case pin
}

enum ScrollFinalFrameStatus: Equatable {
    case settled
    case skippedAtLimit
    case tooFast
    case timedOut
    case failed
}

private struct ScrollFinalFrameObservation {
    private static let timeoutSeconds: TimeInterval = 1.5
    private static let minimumObservationSeconds: TimeInterval = 0.36
    private static let quietSeconds: TimeInterval = 0.24

    let startedAt: TimeInterval
    var awaitingWheelMovement: Bool
    var lastMovementAt: TimeInterval?
    var terminalStatus: ScrollFinalFrameStatus?

    mutating func observe(_ status: String, at now: TimeInterval, afterWheelInput: Bool) {
        guard terminalStatus == nil else { return }
        switch status {
        case "stitched":
            if afterWheelInput { awaitingWheelMovement = false }
            lastMovementAt = now
        case "too_fast":
            terminalStatus = .tooFast
        case "limit_reached":
            terminalStatus = .skippedAtLimit
        default:
            break
        }
    }

    func status(at now: TimeInterval) -> ScrollFinalFrameStatus? {
        if let terminalStatus { return terminalStatus }
        if now - startedAt >= Self.timeoutSeconds { return .timedOut }
        // ScreenCaptureKit can stop delivering complete frames when the screen is idle.
        if !awaitingWheelMovement,
           now - startedAt >= Self.minimumObservationSeconds,
           now - (lastMovementAt ?? startedAt) >= Self.quietSeconds {
            return .settled
        }
        return nil
    }
}

enum ScrollBeginFinishDecision: Equatable {
    case proceed(sessionId: UInt64, priorPhase: ScrollUiPhase, wasAwaitingPostWheelFrame: Bool)
    case needsPartialConfirmation
    case rejected
}

enum ScrollUiPhase: Equatable {
    case preparing
    case manual
    case stitched
    case waitingChange
    case needRollback
    case limitReached
    case error
    case finishing
    case exportRetry
}

protocol ScrollCaptureBackend: AnyObject {
    func start(maxHeight: UInt32?) throws -> ScrollStartResult
    func pushFrame(
        sessionId: UInt64,
        bytes: UnsafePointer<UInt8>,
        bufferLen: Int,
        width: UInt32,
        height: UInt32,
        stride: UInt32,
        includePreview: Bool
    ) throws -> ScrollTickResult
    func finish(sessionId: UInt64) throws -> ScrollFinishResult
    func cancel(sessionId: UInt64)
}

protocol ScrollWheelDriver: AnyObject {
    func currentCursorQuartz() -> CGPoint
    func warpCursorQuartz(to point: CGPoint)
    func sendVerticalScroll(pixels: Int32)
}

protocol ScrollResultExporter: AnyObject {
    func copyPng(at path: String) throws
    func savePngToDesktop(at path: String) throws -> String
    func pinPng(at path: String, width: UInt32, height: UInt32) throws
    func savePngAs(from path: String) throws -> String?
    func deleteTempFile(at path: String)
}

final class PinClipScrollBackend: ScrollCaptureBackend {
    private let client: PinClipClient

    init(client: PinClipClient) {
        self.client = client
    }

    func start(maxHeight: UInt32? = nil) throws -> ScrollStartResult {
        try client.startScrollCapture(maxHeight: maxHeight)
    }

    func pushFrame(
        sessionId: UInt64,
        bytes: UnsafePointer<UInt8>,
        bufferLen: Int,
        width: UInt32,
        height: UInt32,
        stride: UInt32,
        includePreview: Bool
    ) throws -> ScrollTickResult {
        try client.pushScrollBgra(
            sessionId: sessionId,
            bytes: bytes,
            bufferLen: bufferLen,
            width: width,
            height: height,
            stride: stride,
            includePreview: includePreview
        )
    }

    func finish(sessionId: UInt64) throws -> ScrollFinishResult {
        try client.finishScrollCapture(sessionId: sessionId)
    }

    func cancel(sessionId: UInt64) {
        client.cancelScrollCapture(sessionId: sessionId)
    }
}

/// Deterministic 9-state scrolling capture coordinator shared between `ScrollCaptureController` and XCTest (UI-01..UI-09).
final class ScrollCaptureStateMachine {
    static let maxConsecutiveUnchangedForAutoStop = 6
    static let maxConsecutiveCaptureErrors = 5
    static let firstFrameTimeoutSeconds: TimeInterval = 5.0
    static let autoScrollNoFrameTimeoutSeconds: TimeInterval = 1.5
    static let stationaryWheelResponseSeconds: TimeInterval = 0.45

    private let backend: ScrollCaptureBackend
    private let wheel: ScrollWheelDriver
    private let exporter: ScrollResultExporter
    private let viewportHeight: UInt32
    private let anchorQuartz: CGPoint
    private let now: () -> TimeInterval
    private let lock = NSLock()

    private(set) var phase: ScrollUiPhase = .preparing
    private(set) var sessionId: UInt64 = 0
    private var sessionActive = false
    private(set) var isClosed = false
    private(set) var hasFirstFrame = false
    private(set) var autoScrollEnabled = false
    private(set) var awaitingPostWheelFrame = false
    private var wheelSentAt: TimeInterval = 0
    private var consecutiveUnchanged = 0
    private var consecutiveErrors = 0
    private var adaptiveScrollPixels: Int32 = -120
    private(set) var currentWidth: UInt32
    private(set) var currentHeight: UInt32
    private(set) var lastPreviewB64: String?
    private(set) var lastErrorMessage: String?
    private(set) var pendingFinish: ScrollFinishResult?
    private(set) var pendingAction: ScrollFinishAction = .copy
    private(set) var pendingPartialConfirmation = false

    private let isChinese: Bool
    private var resumeAfterSettleFailure = false
    private var captureInterrupted = false
    private var finalFrameObservation: ScrollFinalFrameObservation?

    // Read UI state under the same lock as the sample queue's writes.
    struct Snapshot {
        let phase: ScrollUiPhase
        let hasFirstFrame: Bool
        let autoScrollEnabled: Bool
        let currentWidth: UInt32
        let currentHeight: UInt32
        let lastErrorMessage: String?
        let pendingAction: ScrollFinishAction
        let pendingPartialConfirmation: Bool
    }

    var snapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(phase: phase, hasFirstFrame: hasFirstFrame, autoScrollEnabled: autoScrollEnabled,
                        currentWidth: currentWidth, currentHeight: currentHeight, lastErrorMessage: lastErrorMessage,
                        pendingAction: pendingAction, pendingPartialConfirmation: pendingPartialConfirmation)
    }

    var shouldReleaseCapturer: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isClosed || phase == .exportRetry || phase == .limitReached
            || (phase == .error && !resumeAfterSettleFailure)
    }

    var isExportLocked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return phase == .finishing || phase == .exportRetry
    }

    var canAutoScroll: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isClosed && sessionActive && (autoScrollEnabled || !awaitingPostWheelFrame)
            && hasFirstFrame && (phase == .manual || phase == .stitched || phase == .waitingChange)
    }

    var canExport: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed && sessionActive && hasFirstFrame else { return false }
        switch phase {
        case .manual, .stitched, .waitingChange, .needRollback, .limitReached, .error:
            return true
        case .preparing, .finishing, .exportRetry:
            return false
        }
    }

    var shouldContinueSampling: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed && sessionActive && !pendingPartialConfirmation else { return false }
        switch phase {
        case .preparing, .manual, .stitched, .waitingChange, .needRollback:
            return true
        case .limitReached, .error, .finishing, .exportRetry:
            return false
        }
    }

    var shouldObserveFinalFrame: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finalFrameObservation != nil && finalFrameObservation?.terminalStatus == nil
    }

    init(
        backend: ScrollCaptureBackend,
        wheel: ScrollWheelDriver,
        exporter: ScrollResultExporter,
        viewportWidth: UInt32,
        viewportHeight: UInt32,
        anchorQuartz: CGPoint,
        isChinese: Bool = false,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.isChinese = isChinese
        self.backend = backend
        self.wheel = wheel
        self.exporter = exporter
        self.currentWidth = viewportWidth
        self.currentHeight = viewportHeight
        self.viewportHeight = max(48, viewportHeight)
        self.anchorQuartz = anchorQuartz
        self.now = now
    }

    @discardableResult
    func start(maxHeight: UInt32? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return false }
        do {
            let started = try backend.start(maxHeight: maxHeight)
            sessionId = started.session_id
            sessionActive = true
            captureInterrupted = false
            hasFirstFrame = false
            autoScrollEnabled = false
            awaitingPostWheelFrame = false
            finalFrameObservation = nil
            consecutiveUnchanged = 0
            consecutiveErrors = 0
            phase = .preparing
            lastErrorMessage = nil
            return true
        } catch {
            sessionActive = false
            phase = .error
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func toggleAutoScroll() -> Bool {
        lock.lock()
        if autoScrollEnabled {
            stopAutoScrollLocked()
            lock.unlock()
            return false
        }
        guard !isClosed && sessionActive && !awaitingPostWheelFrame,
              hasFirstFrame && (phase == .manual || phase == .stitched || phase == .waitingChange) else {
            lock.unlock()
            return false
        }
        autoScrollEnabled = true
        consecutiveUnchanged = 0
        let anchor = anchorQuartz
        lock.unlock()
        wheel.warpCursorQuartz(to: anchor)
        return true
    }

    func stopAutoScroll() {
        lock.lock()
        stopAutoScrollLocked()
        lock.unlock()
    }

    // Stopping input cannot acknowledge a wheel event already sent to the OS.
    private func stopAutoScrollLocked() {
        autoScrollEnabled = false
        consecutiveUnchanged = 0
    }

    func processFrame(
        bytes: UnsafePointer<UInt8>,
        bufferLen: Int,
        width: UInt32,
        height: UInt32,
        stride: UInt32,
        includePreview: Bool,
        allowDuringFinishing: Bool = false
    ) -> ScrollTickResult? {
        lock.lock()
        guard !isClosed && sessionActive && !pendingPartialConfirmation,
              !allowDuringFinishing || phase == .finishing else {
            lock.unlock()
            return nil
        }
        switch phase {
        case .preparing, .manual, .stitched, .waitingChange, .needRollback:
            break
        case .finishing where finalFrameObservation != nil && finalFrameObservation?.terminalStatus == nil:
            break
        case .limitReached, .error, .finishing, .exportRetry:
            lock.unlock()
            return nil
        }
        let sid = sessionId
        let receivedAt = now()
        let withPreview = includePreview && phase != .finishing
        lock.unlock()

        let tick: ScrollTickResult
        do {
            tick = try backend.pushFrame(
                sessionId: sid,
                bytes: bytes,
                bufferLen: bufferLen,
                width: width,
                height: height,
                stride: stride,
                includePreview: withPreview
            )
        } catch {
            if error.localizedDescription == "scroll_session_stale" {
                return nil
            }
            recordCaptureFailure(error.localizedDescription)
            return nil
        }

        return applyTickResult(tick, allowDuringFinishing: allowDuringFinishing, receivedAt: receivedAt)
    }

    /// Exposed internally so unit tests can drive exact tick sequences without raw buffers.
    @discardableResult
    func applyTickResult(
        _ tick: ScrollTickResult, allowDuringFinishing: Bool = false, receivedAt: TimeInterval? = nil
    ) -> ScrollTickResult? {
        lock.lock()
        defer { lock.unlock() }

        guard !isClosed && sessionActive && !pendingPartialConfirmation && tick.session_id == sessionId else {
            return nil
        }
        let wheelAgeAtCapture = (receivedAt ?? now()) - wheelSentAt
        if phase == .finishing {
            // A frame submitted just before Finish may still be returning from the backend.
            guard finalFrameObservation != nil else { return nil }
            currentWidth = tick.width
            currentHeight = tick.height
            finalFrameObservation?.observe(tick.status, at: now(), afterWheelInput: wheelAgeAtCapture >= 0)
            if tick.status == "stitched", wheelAgeAtCapture >= 0 { awaitingPostWheelFrame = false }
            return tick
        }
        guard !allowDuringFinishing,
              phase != .error && phase != .exportRetry && phase != .limitReached else { return nil }

        consecutiveErrors = 0
        currentWidth = tick.width
        currentHeight = tick.height
        if let b64 = tick.preview_png_b64, !b64.isEmpty {
            lastPreviewB64 = b64
        }

        switch tick.status {
        case "initialized":
            hasFirstFrame = true
            phase = .manual
            awaitingPostWheelFrame = false

        case "stitched":
            hasFirstFrame = true
            consecutiveUnchanged = 0
            if wheelAgeAtCapture >= 0 { awaitingPostWheelFrame = false }
            if phase == .needRollback {
                stopAutoScrollLocked()
                phase = .manual
            } else {
                phase = .stitched
                if autoScrollEnabled {
                    adjustAdaptiveScrollStep(addedRows: tick.added_rows)
                }
            }

        case "unchanged":
            if awaitingPostWheelFrame {
                guard wheelAgeAtCapture >= Self.stationaryWheelResponseSeconds else { return tick }
                awaitingPostWheelFrame = false
            }
            if phase == .needRollback {
                stopAutoScrollLocked()
            } else if hasFirstFrame {
                phase = .waitingChange
                if autoScrollEnabled {
                    consecutiveUnchanged += 1
                    if consecutiveUnchanged >= Self.maxConsecutiveUnchangedForAutoStop {
                        stopAutoScrollLocked()
                        phase = .manual
                    }
                }
            }

        case "too_fast":
            stopAutoScrollLocked()
            phase = .needRollback

        case "limit_reached":
            hasFirstFrame = true
            stopAutoScrollLocked()
            phase = .limitReached

        default:
            break
        }

        return tick
    }

    @discardableResult
    func tryStepAutoScroll() -> Bool {
        lock.lock()
        guard autoScrollEnabled && !isClosed && sessionActive else {
            lock.unlock()
            return false
        }
        guard phase == .manual || phase == .stitched || phase == .waitingChange else {
            stopAutoScrollLocked()
            lock.unlock()
            return false
        }
        let anchor = anchorQuartz
        let delta = adaptiveScrollPixels
        lock.unlock()

        // Always check cursor movement FIRST even while waiting for a frame callback (P1-5).
        let cursor = wheel.currentCursorQuartz()
        if abs(cursor.x - anchor.x) > 28 || abs(cursor.y - anchor.y) > 28 {
            stopAutoScroll()
            return false
        }

        lock.lock()
        // Never emit another wheel step while awaiting feedback OR during capture error recovery (P1-5).
        guard autoScrollEnabled && !isClosed && sessionActive && !awaitingPostWheelFrame && consecutiveErrors == 0 else {
            lock.unlock()
            return false
        }
        awaitingPostWheelFrame = true
        wheelSentAt = now()
        wheel.sendVerticalScroll(pixels: delta)
        lock.unlock()
        return true
    }

    func recordCaptureFailure(_ reason: String, immediate: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        if immediate {
            captureInterrupted = true
            resumeAfterSettleFailure = false
        }
        guard !isClosed && phase != .exportRetry && phase != .limitReached else {
            return
        }
        if phase == .finishing {
            if finalFrameObservation != nil && finalFrameObservation?.terminalStatus == nil {
                finalFrameObservation?.terminalStatus = .failed
                lastErrorMessage = reason
            }
            return
        }
        // Keep awaitingPostWheelFrame intact on failure so wheel injection pauses until valid feedback resumes (P1-5).
        consecutiveErrors += 1
        if immediate || consecutiveErrors >= Self.maxConsecutiveCaptureErrors {
            stopAutoScrollLocked()
            phase = .error
            lastErrorMessage = reason
        }
    }

    /// Handles first-frame startup stalls or post-wheel no-frame stalls without falsely treating missing callbacks as bottom-of-page (P1-5).
    func checkNoFrameTimeout(elapsedSecondsSinceLastFrame: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed && sessionActive else { return }
        if phase == .preparing && !hasFirstFrame && elapsedSecondsSinceLastFrame >= Self.firstFrameTimeoutSeconds {
            stopAutoScrollLocked()
            phase = .error
            lastErrorMessage = L10n.Scroll.firstFrameTimeout.resolve(isChinese: isChinese)
            return
        }
        if autoScrollEnabled && awaitingPostWheelFrame && elapsedSecondsSinceLastFrame >= Self.autoScrollNoFrameTimeoutSeconds {
            stopAutoScrollLocked()
            if phase == .stitched || phase == .waitingChange {
                phase = .manual
            }
        }
    }

    func dismissPartialConfirmation() {
        lock.lock()
        if pendingPartialConfirmation && resumeAfterSettleFailure && !isClosed && sessionActive {
            phase = .needRollback
            lastErrorMessage = nil
        }
        resumeAfterSettleFailure = false
        pendingPartialConfirmation = false
        lock.unlock()
    }

    private func adjustAdaptiveScrollStep(addedRows: UInt32) {
        let targetMin = max(36, viewportHeight / 5)
        let targetMax = max(120, (viewportHeight * 2) / 5)
        if addedRows > targetMax && adaptiveScrollPixels < -48 {
            adaptiveScrollPixels = min(-48, adaptiveScrollPixels + 24)
        } else if addedRows > 0 && addedRows < targetMin && adaptiveScrollPixels > -220 {
            adaptiveScrollPixels = max(-220, adaptiveScrollPixels - 24)
        }
    }

    struct ExportOutcome {
        let completed: Bool
        let savedPath: String?
        let error: String?
    }

    func beginFinish(action: ScrollFinishAction, allowPartialExport: Bool = false) -> ScrollBeginFinishDecision {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed && sessionActive && hasFirstFrame && (!allowPartialExport || pendingPartialConfirmation) else { return .rejected }
        if !allowPartialExport && (phase == .needRollback || phase == .error) {
            stopAutoScrollLocked()
            pendingAction = action
            pendingPartialConfirmation = true
            return .needsPartialConfirmation
        }
        switch phase {
        case .manual, .stitched, .waitingChange, .needRollback, .limitReached, .error:
            resumeAfterSettleFailure = false
            let prior = phase
            let wasAwaiting = awaitingPostWheelFrame
            stopAutoScrollLocked()
            pendingPartialConfirmation = false
            phase = .finishing
            pendingAction = action
            finalFrameObservation = allowPartialExport || prior == .limitReached ? nil
                : ScrollFinalFrameObservation(startedAt: now(), awaitingWheelMovement: wasAwaiting)
            return .proceed(sessionId: sessionId, priorPhase: prior, wasAwaitingPostWheelFrame: wasAwaiting)
        case .preparing, .finishing, .exportRetry:
            return .rejected
        }
    }

    /// Called on the sample queue so settling cannot finish between accepting a frame and stitching it.
    func takeFinalFrameStatus() -> ScrollFinalFrameStatus? {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, let observation = finalFrameObservation else { return .failed }
        let status = observation.status(at: now())
        if status != nil { finalFrameObservation = nil }
        return status
    }

    func abortFinishingForUnreliableFinalFrame(status: ScrollFinalFrameStatus, error: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed && phase == .finishing else { return }
        finalFrameObservation = nil
        resumeAfterSettleFailure = !captureInterrupted
        phase = (status == .tooFast && !captureInterrupted) ? .needRollback : .error
        if let error, !error.isEmpty {
            lastErrorMessage = error
        } else if status == .timedOut {
            lastErrorMessage = L10n.Scroll.confirmPartialHint.resolve(isChinese: isChinese)
        }
        pendingPartialConfirmation = true
    }

    func completeFinishAndExport(sessionId sid: UInt64, action: ScrollFinishAction) -> ExportOutcome {
        lock.lock()
        guard !isClosed && sessionActive && sid == sessionId && phase == .finishing else {
            lock.unlock()
            return ExportOutcome(completed: false, savedPath: nil, error: nil)
        }
        finalFrameObservation = nil
        lock.unlock()

        let finishResult: ScrollFinishResult
        do {
            finishResult = try backend.finish(sessionId: sid)
        } catch {
            lock.lock()
            if !isClosed {
                phase = .error
                lastErrorMessage = error.localizedDescription
            }
            lock.unlock()
            return ExportOutcome(completed: false, savedPath: nil, error: error.localizedDescription)
        }

        lock.lock()
        if isClosed {
            lock.unlock()
            exporter.deleteTempFile(at: finishResult.png_path)
            return ExportOutcome(completed: false, savedPath: nil, error: nil)
        }
        sessionActive = false
        pendingFinish = finishResult
        lock.unlock()

        return executeExport(action: action, saveAs: false)
    }

    func retryPendingExport(overrideAction: ScrollFinishAction? = nil, saveAs: Bool = false) -> ExportOutcome {
        lock.lock()
        guard !isClosed && phase == .exportRetry && pendingFinish != nil else {
            lock.unlock()
            return ExportOutcome(completed: false, savedPath: nil, error: nil)
        }
        let action = overrideAction ?? pendingAction
        pendingAction = action
        lock.unlock()
        return executeExport(action: action, saveAs: saveAs)
    }

    private func executeExport(action: ScrollFinishAction, saveAs: Bool) -> ExportOutcome {
        lock.lock()
        let pending = pendingFinish
        lock.unlock()

        guard let pending, FileManager.default.fileExists(atPath: pending.png_path) else {
            lock.lock()
            pendingFinish = nil
            phase = .error
            lastErrorMessage = L10n.Scroll.fileUnavailable.resolve(isChinese: isChinese)
            lock.unlock()
            return ExportOutcome(completed: false, savedPath: nil, error: L10n.Scroll.fileUnavailable.resolve(isChinese: isChinese))
        }

        do {
            var savedPath: String?
            if saveAs {
                guard let chosen = try exporter.savePngAs(from: pending.png_path) else {
                    return ExportOutcome(completed: false, savedPath: nil, error: nil)
                }
                savedPath = chosen
                exporter.deleteTempFile(at: pending.png_path)
            } else {
                switch action {
                case .copy:
                    try exporter.copyPng(at: pending.png_path)
                    exporter.deleteTempFile(at: pending.png_path)
                case .save:
                    savedPath = try exporter.savePngToDesktop(at: pending.png_path)
                    exporter.deleteTempFile(at: pending.png_path)
                case .pin:
                    try exporter.pinPng(at: pending.png_path, width: pending.width, height: pending.height)
                }
            }

            lock.lock()
            pendingFinish = nil
            isClosed = true
            lock.unlock()
            return ExportOutcome(completed: true, savedPath: savedPath, error: nil)
        } catch {
            lock.lock()
            if !isClosed {
                phase = .exportRetry
                lastErrorMessage = error.localizedDescription
            }
            lock.unlock()
            return ExportOutcome(completed: false, savedPath: nil, error: error.localizedDescription)
        }
    }

    @discardableResult
    func tryCancelOrDiscard(force: Bool = false) -> Bool {
        lock.lock()
        if isClosed {
            lock.unlock()
            return true
        }
        if !force && phase == .finishing {
            lock.unlock()
            return false
        }
        isClosed = true
        finalFrameObservation = nil
        stopAutoScrollLocked()
        let sidToCancel = sessionActive ? sessionId : nil
        sessionActive = false
        let pngToDelete = pendingFinish?.png_path
        pendingFinish = nil
        lock.unlock()

        if let sid = sidToCancel {
            backend.cancel(sessionId: sid)
        }
        if let png = pngToDelete {
            exporter.deleteTempFile(at: png)
        }
        return true
    }
}
