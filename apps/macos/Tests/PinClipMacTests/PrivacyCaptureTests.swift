import CoreGraphics
import Foundation
import XCTest
@testable import PinClipMac

final class PrivacyCaptureTests: XCTestCase {
    private let size = CGSize(width: 8, height: 8)
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    func testPrivacyPixelsKeepTopDownBgraOrder() throws {
        let pixels = try XCTUnwrap(ScreenFreezeCapture.privacyPixels(
            from: twoColorImage(), localRect: CGRect(origin: .zero, size: size), viewSize: size
        ))
        XCTAssertEqual(Array(pixels.data.prefix(3)), [0, 0, 255])
        XCTAssertEqual(Array(pixels.data[(7 * 8 * 4)..<(7 * 8 * 4 + 3)]), [255, 0, 0])
    }

    func testSolidMaskCoversDifferentSourcePixelsWithoutMosaicImage() throws {
        let bounds = CGRect(origin: .zero, size: size)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(try twoColorImage(), in: bounds)
        context.translateBy(x: 0, y: 8)
        context.scaleBy(x: 1, y: -1)
        AnnotationRenderer.drawAll(
            [.redaction(CGRect(x: 1.25, y: 1.25, width: 4, height: 5), solid: true)],
            in: context, canvasBounds: bounds, mosaicImage: nil, mosaicBounds: bounds
        )
        let pixels = try XCTUnwrap(ScreenFreezeCapture.privacyPixels(
            from: XCTUnwrap(context.makeImage()), localRect: bounds, viewSize: size
        ))
        func rgb(_ x: Int, _ y: Int) -> [UInt8] {
            let offset = (y * 8 + x) * 4
            return Array(pixels.data[offset..<(offset + 3)])
        }
        XCTAssertEqual(rgb(2, 2), rgb(2, 5))
        XCTAssertEqual(rgb(0, 2), [0, 0, 255])
        XCTAssertEqual(rgb(0, 5), [255, 0, 0])
    }

    func testCopyUsesVisibleAnnotationsAndRetainsManualMosaic() {
        let bounds = CGRect(origin: .zero, size: size)
        let annotations: [AnnotationItem] = [
            .redaction(bounds),
            .mosaic([.zero, CGPoint(x: 4, y: 4)], 2),
            .redaction(bounds, solid: true),
        ]
        let hidden = ScreenshotOverlayNSView.visibleAnnotations(annotations, hidingPrivacyMasks: true)
        XCTAssertEqual(hidden.count, 1)
        guard let first = hidden.first, case .mosaic = first else {
            XCTFail("Copy should retain the manually drawn mosaic")
            return
        }
        let shown = ScreenshotOverlayNSView.visibleAnnotations(annotations, hidingPrivacyMasks: false)
        XCTAssertEqual(shown.count, annotations.count)
    }

    private func twoColorImage() throws -> CGImage {
        var bytes = [UInt8]()
        for y in 0..<8 {
            let pixel: [UInt8] = y < 4 ? [255, 0, 0, 255] : [0, 0, 255, 255]
            for _ in 0..<8 { bytes.append(contentsOf: pixel) }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        return try XCTUnwrap(CGImage(
            width: 8, height: 8, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 32,
            space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }
}
