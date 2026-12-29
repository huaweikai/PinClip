import AppKit
import XCTest
@testable import PinClipMac

final class AnnotationGeometryTests: XCTestCase {
    func testSnapKeepsDiagonalAtRightAndLeftEdges() {
        let limit = CGRect(x: 0, y: 0, width: 100, height: 100)
        XCTAssertEqual(AnnotationGeometry.snappedLineEnd(from: CGPoint(x: 95, y: 10), to: CGPoint(x: 100, y: 20), in: limit),
                       CGPoint(x: 100, y: 15))
        XCTAssertEqual(AnnotationGeometry.snappedLineEnd(from: CGPoint(x: 5, y: 10), to: CGPoint(x: 0, y: 20), in: limit),
                       CGPoint(x: 0, y: 15))
        XCTAssertEqual(AnnotationGeometry.snappedLineEnd(from: CGPoint(x: 95, y: 10), to: CGPoint(x: 115, y: 30), in: limit),
                       CGPoint(x: 100, y: 15))
        XCTAssertEqual(AnnotationGeometry.snappedLineEnd(from: CGPoint(x: 5, y: 10), to: CGPoint(x: -15, y: 30), in: limit),
                       CGPoint(x: 0, y: 15))
    }

    func testMovingTextPreservesLargeImageFontSize() {
        let start = CGPoint(x: 40, y: 60)
        let text = AnnotationItem.text(start, "Test", .black, 200)
        let limit = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let bounds = AnnotationGeometry.annotationBounds(for: text)
        let target = AnnotationGeometry.moveBounds(bounds, by: CGPoint(x: 20, y: 30), in: limit)
        let result = AnnotationGeometry.transformedAnnotation(text, from: bounds, to: target, limit: limit)
        guard case .text(let origin, _, _, let fontSize) = result else { return XCTFail("Expected text annotation") }
        XCTAssertEqual(origin, CGPoint(x: 60, y: 90))
        XCTAssertEqual(fontSize, 200)
    }

    func testUndoRestoresDeletedAndResizedLine() {
        let history = AnnotationHistory()
        let start = CGPoint(x: 20, y: 30)
        let end = CGPoint(x: 50, y: 30)
        let moved = CGPoint(x: 80, y: 30)
        history.append(.line(start, end, .black, 2))
        let id = history.id(at: 0)
        history.replace(at: 0, with: .line(start, moved, .black, 2))
        history.remove(at: 0)
        XCTAssertTrue(history.isEmpty)
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.index(forID: id), 0)
        if case .line(_, let restored, _, _) = history[0] { XCTAssertEqual(restored, moved) }
        else { XCTFail("Undo did not restore the resized line") }
        XCTAssertTrue(history.undo())
        if case .line(_, let restored, _, _) = history[0] { XCTAssertEqual(restored, end) }
        else { XCTFail("Undo did not restore the original line") }
    }
}
