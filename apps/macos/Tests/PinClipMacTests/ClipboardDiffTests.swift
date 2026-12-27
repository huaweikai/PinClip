import AppKit
import XCTest
@testable import PinClipMac

final class ClipboardDiffTests: XCTestCase {
    @MainActor
    func testFocusAndStaleDiffCallbacks() throws {
        _ = NSApplication.shared
        let locale = ThemeLocaleService()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 580),
                              styleMask: .titled, backing: .buffered, defer: true)
        let view = ClipboardDiffOverlayView(frame: window.contentLayoutRect)
        window.contentView = view
        let rows = (1...32).map {
            ClipboardDiffOverlayView.Candidate(id: Int64($0), label: "#\($0)",
                                               previewContent: "row\($0)", isTruncated: false)
        }
        var pending: [(Result<TextDiffResult, Error>) -> Void] = []
        view.onResolveContent = { _, text, _, done in done(text) }
        view.onRunDiff = { input, done in
            XCTAssertEqual(input.left, "row32")
            XCTAssertEqual(input.right, "row31")
            pending.append(done)
        }
        func present() {
            view.present(candidates: rows, leftIndex: 31, rightIndex: 30, locale: locale)
        }
        present()
        view.focusDocument()
        XCTAssertTrue(window.firstResponder is NSTextView)
        let result = TextDiffResult(identical: false, can_semantic_json: false, semantic_json_applied: false,
                                    added_lines: 1, removed_lines: 1, unchanged_lines: 0, lines: [], truncated: false)
        func buttons(in root: NSView) -> [NSButton] {
            root.subviews.compactMap { $0 as? NSButton } + root.subviews.flatMap { buttons(in: $0) }
        }
        let copy = try XCTUnwrap(buttons(in: view).first { $0.title == locale.str(L10n.Dev.diffCopy) })
        XCTAssertFalse(copy.isEnabled)
        pending.removeFirst()(.success(result))
        XCTAssertTrue(copy.isEnabled)
        present()
        XCTAssertFalse(copy.isEnabled)
        present()
        pending.removeFirst()(.success(result))
        XCTAssertFalse(copy.isEnabled)
        pending.removeFirst()(.failure(PinClipCoreError.message("diff_limit")))
        XCTAssertFalse(copy.isEnabled)
        present()
        view.clear()
        pending.removeFirst()(.success(result))
        XCTAssertFalse(copy.isEnabled)
    }

    func testPreviewAndFullExportRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = try PinClipClient(dataDir: directory.path)
        defer { client.shutdown() }
        let text = "  demo\n"
        let qr = try client.devGenerateQrPng(text: text)
        defer { try? FileManager.default.removeItem(atPath: qr.png_path) }
        XCTAssertEqual(try client.detectQrInImageFile(qr.png_path), [text])

        let prefix = String(repeating: "same\n", count: 1200)
        let result = try client.devDiffText(left: prefix + "a", right: prefix + "b")
        XCTAssertFalse(result.truncated)
        XCTAssertEqual(result.lines.last?.right_line, 1201)
        let patch = try client.devDiffPatch(left: prefix + "a", right: prefix + "b", semanticJson: true)
        XCTAssertTrue(patch.hasSuffix("-a\n+b"))
        XCTAssertEqual(patch.components(separatedBy: "\n").count, 1202)
    }
}
