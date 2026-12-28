import Foundation
import XCTest
@testable import PinClipMac

final class ScrollCaptureTests: XCTestCase {
    private final class FakeScrollBackend: ScrollCaptureBackend {
        var nextSessionId: UInt64 = 1
        var activeSessionId: UInt64 = 0
        var finishCalls = 0
        var cancelCalls = 0
        var tempDir: URL

        init(tempDir: URL) {
            self.tempDir = tempDir
        }

        func start(maxHeight: UInt32?) throws -> ScrollStartResult {
            activeSessionId = nextSessionId
            nextSessionId += 1
            return ScrollStartResult(session_id: activeSessionId, max_height: maxHeight ?? 20_000)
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
            guard sessionId == activeSessionId else {
                throw PinClipCoreError.message("scroll_session_stale")
            }
            return ScrollTickResult(
                status: "unchanged",
                session_id: sessionId,
                width: width,
                height: height,
                added_rows: 0,
                frames: 1,
                preview_png_b64: nil
            )
        }

        func finish(sessionId: UInt64) throws -> ScrollFinishResult {
            finishCalls += 1
            let url = tempDir.appendingPathComponent("mac_scroll_\(sessionId)_\(finishCalls).png")
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: url)
            return ScrollFinishResult(png_path: url.path, width: 300, height: 640, frames: 2)
        }

        func cancel(sessionId: UInt64) {
            cancelCalls += 1
            if sessionId == activeSessionId {
                activeSessionId = 0
            }
        }
    }

    private final class FakeWheelDriver: ScrollWheelDriver {
        var cursor = CGPoint(x: 200, y: 200)
        var wheelEvents = 0

        func currentCursorQuartz() -> CGPoint { cursor }
        func warpCursorQuartz(to point: CGPoint) { cursor = point }
        func sendVerticalScroll(pixels: Int32) { wheelEvents += 1 }
    }

    private final class FakeExporter: ScrollResultExporter {
        var failCopy = false
        var failPin = false
        var cancelSaveAs = false
        var deletedCount = 0

        func copyPng(at path: String) throws {
            if failCopy { throw PinClipCoreError.message("pasteboard busy") }
        }

        func savePngToDesktop(at path: String) throws -> String {
            path + ".desktop.png"
        }

        func pinPng(at path: String, width: UInt32, height: UInt32) throws {
            if failPin { throw PinClipCoreError.message("pin window init failed") }
        }

        func savePngAs(from path: String) throws -> String? {
            if cancelSaveAs { return nil }
            return path + ".saveas.png"
        }

        func deleteTempFile(at path: String) {
            try? FileManager.default.removeItem(atPath: path)
            deletedCount += 1
        }
    }

    func testFinishWaitsForDelayedWheelMovementAndRestartsQuietPeriod() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var now = 0.0
        let backend = FakeScrollBackend(tempDir: dir)
        let wheel = FakeWheelDriver()
        let sm = ScrollCaptureStateMachine(
            backend: backend, wheel: wheel, exporter: FakeExporter(),
            viewportWidth: 300, viewportHeight: 300, anchorQuartz: CGPoint(x: 200, y: 200),
            now: { now }
        )
        func tick(_ status: String, height: UInt32, finishing: Bool = false) {
            XCTAssertNotNil(sm.applyTickResult(ScrollTickResult(
                status: status, session_id: sm.sessionId, width: 300, height: height,
                added_rows: status == "stitched" ? 40 : 0, frames: 1, preview_png_b64: nil
            ), allowDuringFinishing: finishing))
        }

        XCTAssertTrue(sm.start())
        tick("initialized", height: 300)
        XCTAssertTrue(sm.toggleAutoScroll())
        XCTAssertTrue(sm.tryStepAutoScroll())
        now = 0.08
        tick("unchanged", height: 300)
        XCTAssertFalse(sm.tryStepAutoScroll(), "An early unchanged frame cannot acknowledge the wheel")
        guard case .proceed(let sid, _, true) = sm.beginFinish(action: .copy) else {
            return XCTFail("Finish should still be waiting for the wheel")
        }

        now = 0.48
        tick("unchanged", height: 300, finishing: true)
        XCTAssertNil(sm.takeFinalFrameStatus(), "An unchanged frame cannot confirm the last wheel during export")
        now = 0.55
        tick("stitched", height: 340, finishing: true)
        now = 0.73
        tick("stitched", height: 380, finishing: true)
        now = 0.91
        XCTAssertNil(sm.takeFinalFrameStatus(), "The second increment must restart the quiet window")
        now = 1.0
        XCTAssertEqual(sm.takeFinalFrameStatus(), .settled)
        XCTAssertEqual(sm.currentHeight, 380)
        XCTAssertEqual(backend.finishCalls, 0)
        XCTAssertTrue(sm.completeFinishAndExport(sessionId: sid, action: .copy).completed)
        XCTAssertEqual(backend.finishCalls, 1)
        XCTAssertEqual(wheel.wheelEvents, 1)
    }

    func testUnchangedFramesTimeOutDuringFinishWithAnOutstandingWheel() {
        var now = 0.0
        let backend = FakeScrollBackend(tempDir: FileManager.default.temporaryDirectory)
        let sm = ScrollCaptureStateMachine(
            backend: backend, wheel: FakeWheelDriver(), exporter: FakeExporter(),
            viewportWidth: 300, viewportHeight: 300, anchorQuartz: CGPoint(x: 200, y: 200),
            now: { now }
        )
        XCTAssertTrue(sm.start())
        sm.applyTickResult(ScrollTickResult(
            status: "initialized", session_id: sm.sessionId, width: 300, height: 300,
            added_rows: 300, frames: 1, preview_png_b64: nil
        ))
        XCTAssertTrue(sm.toggleAutoScroll())
        XCTAssertTrue(sm.tryStepAutoScroll())
        guard case .proceed = sm.beginFinish(action: .copy) else {
            return XCTFail("Expected finish observation")
        }
        now = 1.6
        sm.applyTickResult(ScrollTickResult(
            status: "unchanged", session_id: sm.sessionId, width: 300, height: 300,
            added_rows: 0, frames: 1, preview_png_b64: nil
        ), allowDuringFinishing: true)
        XCTAssertEqual(sm.takeFinalFrameStatus(), .timedOut)
        sm.abortFinishingForUnreliableFinalFrame(status: .timedOut)
        XCTAssertTrue(sm.pendingPartialConfirmation)
        XCTAssertEqual(backend.finishCalls, 0)
    }

    func testConfirmedHeightLimitSurvivesCaptureStoppingDuringFinish() {
        let sm = ScrollCaptureStateMachine(
            backend: FakeScrollBackend(tempDir: FileManager.default.temporaryDirectory),
            wheel: FakeWheelDriver(), exporter: FakeExporter(),
            viewportWidth: 300, viewportHeight: 300, anchorQuartz: CGPoint(x: 200, y: 200)
        )
        XCTAssertTrue(sm.start())
        sm.applyTickResult(ScrollTickResult(
            status: "initialized", session_id: sm.sessionId, width: 300, height: 300,
            added_rows: 300, frames: 1, preview_png_b64: nil
        ))
        guard case .proceed = sm.beginFinish(action: .copy) else {
            return XCTFail("Expected finish observation")
        }
        sm.applyTickResult(ScrollTickResult(
            status: "limit_reached", session_id: sm.sessionId, width: 300, height: 512,
            added_rows: 212, frames: 2, preview_png_b64: nil
        ), allowDuringFinishing: true)
        sm.recordCaptureFailure("Stream stopped after reaching the limit", immediate: true)
        XCTAssertEqual(sm.takeFinalFrameStatus(), .skippedAtLimit)
        XCTAssertEqual(sm.currentHeight, 512)
    }

    func testUI01PreFirstFrameAndCancel() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = FakeScrollBackend(tempDir: dir)
        let wheel = FakeWheelDriver()
        let exporter = FakeExporter()
        let sm = ScrollCaptureStateMachine(
            backend: backend,
            wheel: wheel,
            exporter: exporter,
            viewportWidth: 300,
            viewportHeight: 300,
            anchorQuartz: CGPoint(x: 200, y: 200)
        )

        XCTAssertTrue(sm.start())
        XCTAssertEqual(sm.phase, .preparing)
        XCTAssertFalse(sm.canAutoScroll)
        XCTAssertFalse(sm.canExport)
        XCTAssertFalse(sm.toggleAutoScroll())
        XCTAssertEqual(sm.beginFinish(action: .copy), .rejected)
        XCTAssertTrue(sm.tryCancelOrDiscard())
        XCTAssertEqual(wheel.wheelEvents, 0)
        XCTAssertEqual(backend.finishCalls, 0)

        let late = ScrollTickResult(
            status: "initialized",
            session_id: sm.sessionId,
            width: 300,
            height: 300,
            added_rows: 300,
            frames: 1,
            preview_png_b64: nil
        )
        XCTAssertNil(sm.applyTickResult(late))
    }

    func testUI02TooFastHaltsAutoAndRecoversToManual() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = FakeScrollBackend(tempDir: dir)
        let wheel = FakeWheelDriver()
        let exporter = FakeExporter()
        let sm = ScrollCaptureStateMachine(
            backend: backend,
            wheel: wheel,
            exporter: exporter,
            viewportWidth: 300,
            viewportHeight: 300,
            anchorQuartz: CGPoint(x: 200, y: 200)
        )

        sm.start()
        sm.applyTickResult(ScrollTickResult(status: "initialized", session_id: sm.sessionId, width: 300, height: 300, added_rows: 300, frames: 1, preview_png_b64: "p1"))
        XCTAssertTrue(sm.toggleAutoScroll())
        XCTAssertTrue(sm.tryStepAutoScroll())
        XCTAssertEqual(wheel.wheelEvents, 1)

        sm.applyTickResult(ScrollTickResult(status: "too_fast", session_id: sm.sessionId, width: 300, height: 300, added_rows: 0, frames: 1, preview_png_b64: nil))
        XCTAssertEqual(sm.phase, .needRollback)
        XCTAssertFalse(sm.autoScrollEnabled)
        XCTAssertFalse(sm.tryStepAutoScroll())
        XCTAssertEqual(wheel.wheelEvents, 1)
        XCTAssertEqual(sm.lastPreviewB64, "p1")

        sm.applyTickResult(ScrollTickResult(status: "unchanged", session_id: sm.sessionId, width: 300, height: 300, added_rows: 0, frames: 1, preview_png_b64: nil))
        XCTAssertEqual(sm.phase, .needRollback)

        sm.applyTickResult(ScrollTickResult(status: "stitched", session_id: sm.sessionId, width: 300, height: 380, added_rows: 80, frames: 2, preview_png_b64: "p2"))
        XCTAssertEqual(sm.phase, .manual)
        XCTAssertFalse(sm.autoScrollEnabled)
        XCTAssertEqual(sm.currentHeight, 380)
        XCTAssertEqual(sm.lastPreviewB64, "p2")
    }

    func testUI05AndUI06SingleFlightFinishAndExportRetry() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = FakeScrollBackend(tempDir: dir)
        let wheel = FakeWheelDriver()
        let exporter = FakeExporter()
        exporter.failCopy = true
        let sm = ScrollCaptureStateMachine(
            backend: backend,
            wheel: wheel,
            exporter: exporter,
            viewportWidth: 300,
            viewportHeight: 300,
            anchorQuartz: CGPoint(x: 200, y: 200)
        )

        sm.start()
        sm.applyTickResult(ScrollTickResult(status: "initialized", session_id: sm.sessionId, width: 300, height: 300, added_rows: 300, frames: 1, preview_png_b64: nil))
        guard case .proceed(let sid, _, _) = sm.beginFinish(action: .copy) else {
            return XCTFail("Expected .proceed from initialized state")
        }
        XCTAssertFalse(sm.tryCancelOrDiscard())
        XCTAssertEqual(sm.beginFinish(action: .copy), .rejected)

        let out1 = sm.completeFinishAndExport(sessionId: sid, action: .copy)
        XCTAssertFalse(out1.completed)
        XCTAssertEqual(sm.phase, .exportRetry)
        let pendingPath = try XCTUnwrap(sm.pendingFinish?.png_path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingPath))

        exporter.cancelSaveAs = true
        let cancelledSave = sm.retryPendingExport(saveAs: true)
        XCTAssertFalse(cancelledSave.completed)
        XCTAssertEqual(sm.phase, .exportRetry)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingPath))
        exporter.cancelSaveAs = false

        exporter.failCopy = false
        let out2 = sm.retryPendingExport()
        XCTAssertTrue(out2.completed)
        XCTAssertEqual(backend.finishCalls, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingPath))
    }

    func testUI06MissingTemporaryImageDoesNotReopenConsumedSession() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = FakeScrollBackend(tempDir: dir)
        let exporter = FakeExporter()
        exporter.failCopy = true
        let sm = ScrollCaptureStateMachine(
            backend: backend, wheel: FakeWheelDriver(), exporter: exporter,
            viewportWidth: 300, viewportHeight: 300, anchorQuartz: .zero
        )
        XCTAssertTrue(sm.start())
        sm.applyTickResult(ScrollTickResult(status: "initialized", session_id: sm.sessionId,
            width: 300, height: 300, added_rows: 300, frames: 1, preview_png_b64: nil))
        guard case .proceed(let sid, _, _) = sm.beginFinish(action: .copy) else {
            return XCTFail("Expected a live capture")
        }
        XCTAssertFalse(sm.completeFinishAndExport(sessionId: sid, action: .copy).completed)
        let path = try XCTUnwrap(sm.pendingFinish?.png_path)
        try FileManager.default.removeItem(atPath: path)
        XCTAssertFalse(sm.retryPendingExport().completed)
        XCTAssertEqual(sm.phase, .error)
        XCTAssertNil(sm.pendingFinish)
        XCTAssertFalse(sm.canExport)
        XCTAssertEqual(sm.beginFinish(action: .copy), .rejected)
        XCTAssertEqual(backend.finishCalls, 1)
        XCTAssertTrue(sm.tryCancelOrDiscard())
        XCTAssertEqual(backend.cancelCalls, 0)
    }

    @MainActor
    func testUI04BlocksLiveRecaptureWithPrivacyEdits() {
        let rect = CGRect(x: 3, y: 4, width: 80, height: 40)
        let ordinary = [AnnotationItem.spotlight(rect)]
        XCTAssertFalse(ScreenshotOverlayNSView.blocksScrollCapture(scanning: false, annotations: ordinary))
        XCTAssertTrue(ScreenshotOverlayNSView.blocksScrollCapture(scanning: true, annotations: ordinary))
        for mask in [AnnotationItem.redaction(rect), .mosaic([.zero], 12)] {
            XCTAssertTrue(ScreenshotOverlayNSView.blocksScrollCapture(scanning: false, annotations: ordinary + [mask]))
        }
    }

    func testP13UnreliableFinalFrameAndPartialConfirmation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = FakeScrollBackend(tempDir: dir)
        let wheel = FakeWheelDriver()
        let exporter = FakeExporter()
        let sm = ScrollCaptureStateMachine(
            backend: backend,
            wheel: wheel,
            exporter: exporter,
            viewportWidth: 300,
            viewportHeight: 300,
            anchorQuartz: CGPoint(x: 200, y: 200)
        )

        sm.start()
        sm.applyTickResult(ScrollTickResult(status: "initialized", session_id: sm.sessionId, width: 300, height: 300, added_rows: 300, frames: 1, preview_png_b64: nil))
        guard case .proceed = sm.beginFinish(action: .copy) else {
            return XCTFail("Expected .proceed")
        }
        sm.abortFinishingForUnreliableFinalFrame(status: .tooFast)
        XCTAssertEqual(sm.phase, .needRollback)
        XCTAssertTrue(sm.pendingPartialConfirmation)
        XCTAssertEqual(backend.finishCalls, 0)

        // Direct copy from NeedRollback requires explicit partial confirmation
        sm.dismissPartialConfirmation()
        XCTAssertEqual(sm.beginFinish(action: .copy), .needsPartialConfirmation)
        XCTAssertEqual(backend.finishCalls, 0)

        guard case .proceed(let confirmedSid, _, _) = sm.beginFinish(action: .copy, allowPartialExport: true) else {
            return XCTFail("Expected .proceed when allowPartialExport == true")
        }
        let outcome = sm.completeFinishAndExport(sessionId: confirmedSid, action: .copy)
        XCTAssertTrue(outcome.completed)
        XCTAssertEqual(backend.finishCalls, 1)
    }

    func testContinueAfterUnreliableFrameKeepsStreamAndSession() {
        for failure in [ScrollFinalFrameStatus.tooFast, .failed, .timedOut] {
            let backend = FakeScrollBackend(tempDir: FileManager.default.temporaryDirectory)
            let sm = ScrollCaptureStateMachine(
                backend: backend, wheel: FakeWheelDriver(), exporter: FakeExporter(),
                viewportWidth: 300, viewportHeight: 300, anchorQuartz: .zero)
            XCTAssertTrue(sm.start())
            let sid = sm.sessionId
            sm.applyTickResult(ScrollTickResult(status: "initialized", session_id: sid, width: 300,
                height: 300, added_rows: 300, frames: 1, preview_png_b64: nil))
            guard case .proceed = sm.beginFinish(action: .save) else { return XCTFail("Expected finish") }
            XCTAssertFalse(sm.shouldReleaseCapturer)
            sm.abortFinishingForUnreliableFinalFrame(status: failure)
            XCTAssertFalse(sm.shouldReleaseCapturer)
            XCTAssertFalse(sm.shouldContinueSampling)
            let next = ScrollTickResult(status: "stitched", session_id: sid, width: 300,
                height: 380, added_rows: 80, frames: 2, preview_png_b64: nil)
            XCTAssertNil(sm.applyTickResult(next))
            sm.dismissPartialConfirmation()
            XCTAssertTrue(sm.shouldContinueSampling)
            XCTAssertEqual(sm.beginFinish(action: .save, allowPartialExport: true), .rejected)
            XCTAssertFalse(sm.autoScrollEnabled)
            sm.applyTickResult(next)
            XCTAssertEqual(sm.phase, .manual)
            XCTAssertEqual(sm.currentHeight, 380)
            XCTAssertEqual(backend.finishCalls, 0)
            XCTAssertTrue(sm.tryCancelOrDiscard())
        }
    }

    func testP14PinFailurePreservesPngAndAtomicSaveAs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = FakeScrollBackend(tempDir: dir)
        let wheel = FakeWheelDriver()
        let exporter = FakeExporter()
        exporter.failPin = true
        let sm = ScrollCaptureStateMachine(
            backend: backend,
            wheel: wheel,
            exporter: exporter,
            viewportWidth: 300,
            viewportHeight: 300,
            anchorQuartz: CGPoint(x: 200, y: 200)
        )

        sm.start()
        sm.applyTickResult(ScrollTickResult(status: "initialized", session_id: sm.sessionId, width: 300, height: 300, added_rows: 300, frames: 1, preview_png_b64: nil))
        guard case .proceed(let sid, _, _) = sm.beginFinish(action: .pin) else {
            return XCTFail("Expected .proceed")
        }
        let res = sm.completeFinishAndExport(sessionId: sid, action: .pin)
        XCTAssertFalse(res.completed)
        XCTAssertEqual(sm.phase, .exportRetry)
        let pendingPath = try XCTUnwrap(sm.pendingFinish?.png_path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingPath))

        // Atomic Save As rejects same-path and preserves existing destination on error
        let dst = dir.appendingPathComponent("existing.png")
        try Data([9, 9, 9, 9]).write(to: dst)
        XCTAssertThrowsError(try MacAppScrollExporter.atomicCopyOverwrite(from: pendingPath, to: pendingPath))
        XCTAssertThrowsError(try MacAppScrollExporter.atomicCopyOverwrite(from: dir.appendingPathComponent("missing.png").path, to: dst.path))
        XCTAssertEqual(try Data(contentsOf: dst), Data([9, 9, 9, 9]))
        try MacAppScrollExporter.atomicCopyOverwrite(from: pendingPath, to: dst.path)
        XCTAssertEqual(try Data(contentsOf: dst), Data([0x89, 0x50, 0x4E, 0x47]))
    }

    func testP15CaptureErrorInhibitsWheelAndTimeouts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = FakeScrollBackend(tempDir: dir)
        let wheel = FakeWheelDriver()
        let exporter = FakeExporter()
        let sm = ScrollCaptureStateMachine(
            backend: backend,
            wheel: wheel,
            exporter: exporter,
            viewportWidth: 300,
            viewportHeight: 300,
            anchorQuartz: CGPoint(x: 200, y: 200)
        )

        sm.start()
        sm.applyTickResult(ScrollTickResult(status: "initialized", session_id: sm.sessionId, width: 300, height: 300, added_rows: 300, frames: 1, preview_png_b64: nil))
        XCTAssertTrue(sm.toggleAutoScroll())
        XCTAssertTrue(sm.tryStepAutoScroll())
        XCTAssertEqual(wheel.wheelEvents, 1)

        // Single capture failure must NOT allow a second wheel step
        sm.recordCaptureFailure("transient error")
        XCTAssertFalse(sm.tryStepAutoScroll())
        XCTAssertEqual(wheel.wheelEvents, 1)

        // Cursor movement while awaiting frame stops auto immediately
        wheel.cursor = CGPoint(x: 280, y: 200)
        XCTAssertFalse(sm.tryStepAutoScroll())
        XCTAssertFalse(sm.autoScrollEnabled)

        XCTAssertFalse(sm.toggleAutoScroll(), "Stopping must not acknowledge an in-flight wheel event")
        sm.applyTickResult(ScrollTickResult(status: "stitched", session_id: sm.sessionId, width: 300, height: 340, added_rows: 40, frames: 2, preview_png_b64: nil))
        XCTAssertTrue(sm.toggleAutoScroll())
        XCTAssertTrue(sm.tryStepAutoScroll())
        sm.checkNoFrameTimeout(elapsedSecondsSinceLastFrame: ScrollCaptureStateMachine.autoScrollNoFrameTimeoutSeconds + 0.2)
        XCTAssertEqual(sm.phase, .manual)
        XCTAssertFalse(sm.canAutoScroll)
        XCTAssertFalse(sm.toggleAutoScroll())
        XCTAssertEqual(wheel.wheelEvents, 2)
        XCTAssertEqual(sm.beginFinish(action: .copy), .proceed(sessionId: sm.sessionId, priorPhase: .manual, wasAwaitingPostWheelFrame: true))
        sm.recordCaptureFailure("stream closed", immediate: true)
        sm.abortFinishingForUnreliableFinalFrame(status: .failed)
        XCTAssertTrue(sm.shouldReleaseCapturer)
        sm.dismissPartialConfirmation()
        XCTAssertFalse(sm.shouldContinueSampling)
        XCTAssertEqual(sm.phase, .error)

        // First-frame timeout moves Preparing -> Error
        let sm2 = ScrollCaptureStateMachine(
            backend: backend,
            wheel: wheel,
            exporter: exporter,
            viewportWidth: 300,
            viewportHeight: 300,
            anchorQuartz: CGPoint(x: 200, y: 200)
        )
        sm2.start()
        sm2.checkNoFrameTimeout(elapsedSecondsSinceLastFrame: ScrollCaptureStateMachine.firstFrameTimeoutSeconds + 0.5)
        XCTAssertEqual(sm2.phase, .error)
    }
}
