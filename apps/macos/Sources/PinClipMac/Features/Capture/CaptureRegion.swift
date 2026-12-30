import AppKit
import CoreGraphics

struct SavedCaptureRegion: Equatable {
    let displayID: CGDirectDisplayID
    let normalizedRect: CGRect
}

/// Pure coordinate-conversion and last-region math shared by screenshot, recording, and scroll capture.
enum CaptureRegionMath {
    static let minimumSide: CGFloat = 8

    static func normalize(localRect: CGRect, in screenSize: CGSize) -> CGRect? {
        let standardized = localRect.standardized
        guard standardized.width >= minimumSide,
              standardized.height >= minimumSide,
              screenSize.width > 0,
              screenSize.height > 0 else {
            return nil
        }
        return CGRect(
            x: standardized.minX / screenSize.width,
            y: standardized.minY / screenSize.height,
            width: standardized.width / screenSize.width,
            height: standardized.height / screenSize.height
        )
    }

    static func resolve(
        saved: SavedCaptureRegion?,
        forDisplay displayID: CGDirectDisplayID,
        screenSize: CGSize
    ) -> CGRect? {
        guard let saved, saved.displayID == displayID else { return nil }
        let bounds = CGRect(origin: .zero, size: screenSize)
        let normalized = saved.normalizedRect
        let rect = CGRect(
            x: normalized.minX * bounds.width,
            y: normalized.minY * bounds.height,
            width: normalized.width * bounds.width,
            height: normalized.height * bounds.height
        )
        let clipped = rect.intersection(bounds)
        guard !clipped.isNull, clipped.width >= minimumSide, clipped.height >= minimumSide else {
            return nil
        }
        return clipped
    }

    /// Converts a flipped top-left local overlay rect into an AppKit bottom-left global screen rect.
    static func localOverlayToAppKitScreen(localRect: CGRect, screenFrame: NSRect) -> NSRect {
        NSRect(
            x: screenFrame.origin.x + localRect.minX,
            y: screenFrame.maxY - localRect.maxY,
            width: localRect.width,
            height: localRect.height
        )
    }

    /// Converts an AppKit bottom-left global screen rect to a Quartz / ScreenCaptureKit top-left global rect.
    static func appKitToQuartz(appKitRect: NSRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: appKitRect.minX,
            y: primaryScreenHeight - appKitRect.maxY,
            width: appKitRect.width,
            height: appKitRect.height
        )
    }
}
