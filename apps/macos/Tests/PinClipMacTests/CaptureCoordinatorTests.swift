import AppKit
import XCTest
@testable import PinClipMac

final class CaptureCoordinatorTests: XCTestCase {
    func testNormalizeAndResolveLastRegionOnSameDisplay() {
        let screenSize = CGSize(width: 1440, height: 900)
        // Reversed drag rect should be standardized before normalizing
        let local = CGRect(x: 360, y: 450, width: -180, height: -225)
        let normalized = CaptureRegionMath.normalize(localRect: local, in: screenSize)
        XCTAssertNotNil(normalized)

        let saved = SavedCaptureRegion(displayID: 42, normalizedRect: normalized!)
        let resolved = CaptureRegionMath.resolve(saved: saved, forDisplay: 42, screenSize: screenSize)
        XCTAssertEqual(resolved, CGRect(x: 180, y: 225, width: 180, height: 225))
    }

    func testResolveRejectsDifferentDisplayOrUndersizedRegion() {
        let screenSize = CGSize(width: 1440, height: 900)
        XCTAssertNil(CaptureRegionMath.normalize(localRect: CGRect(x: 10, y: 10, width: 7, height: 50), in: screenSize))

        let saved = SavedCaptureRegion(
            displayID: 1,
            normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
        )
        XCTAssertNil(CaptureRegionMath.resolve(saved: saved, forDisplay: 2, screenSize: screenSize))

        let tinySaved = SavedCaptureRegion(
            displayID: 1,
            normalizedRect: CGRect(x: 0.999, y: 0.999, width: 0.1, height: 0.1)
        )
        XCTAssertNil(CaptureRegionMath.resolve(saved: tinySaved, forDisplay: 1, screenSize: screenSize))
    }

    func testMultiScreenLocalOverlayToAppKitAndQuartzCoordinateConversion() {
        // Secondary display positioned to the right of a 1080pt tall primary display,
        // offset vertically in AppKit global coordinates.
        let primaryHeight: CGFloat = 1080
        let secondaryFrame = NSRect(x: 1920, y: 100, width: 1440, height: 900)
        // Flipped top-left local selection inside secondary screen
        let localRect = CGRect(x: 100, y: 50, width: 300, height: 200)

        let appKit = CaptureRegionMath.localOverlayToAppKitScreen(localRect: localRect, screenFrame: secondaryFrame)
        XCTAssertEqual(appKit, NSRect(x: 2020, y: 750, width: 300, height: 200))

        let quartz = CaptureRegionMath.appKitToQuartz(appKitRect: appKit, primaryScreenHeight: primaryHeight)
        XCTAssertEqual(quartz, CGRect(x: 2020, y: 130, width: 300, height: 200))
    }

    func testCaptureExportPoliciesMatchArchitectureBoundaries() {
        for action: CaptureExportAction in [.pin, .ocr, .copy, .save] {
            XCTAssertEqual(
                CaptureExportPolicy.forAction(action),
                CaptureExportPolicy(includeAnnotations: true, includeMosaic: true, includeBeautify: true)
            )
        }

        for action: CaptureExportAction in [.translate, .ocrCopy, .ocrTable] {
            XCTAssertEqual(
                CaptureExportPolicy.forAction(action),
                CaptureExportPolicy(includeAnnotations: true, includeMosaic: true, includeBeautify: false)
            )
        }

        XCTAssertEqual(
            CaptureExportPolicy.forAction(.qr),
            CaptureExportPolicy(includeAnnotations: false, includeMosaic: false, includeBeautify: false)
        )
    }
}
