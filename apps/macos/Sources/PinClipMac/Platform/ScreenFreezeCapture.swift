import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

struct WindowSnapCandidate {
    /// Local top-left coordinates within the frozen display overlay (`0...screenWidth`, `0...screenHeight`).
    let rect: CGRect
    let appName: String
    let windowTitle: String

    var displayLabel: String {
        if !windowTitle.isEmpty && windowTitle != appName {
            return "\(appName) — \(windowTitle)"
        }
        return appName
    }
}

struct FrozenScreenSnapshot {
    let screen: NSScreen
    let displayID: CGDirectDisplayID
    let image: CGImage
    let backingScale: CGFloat
    let windows: [WindowSnapCandidate]
}

struct PrivacyPixels {
    let data: Data
    let width: UInt32
    let height: UInt32
}

enum ScreenFreezeCapture {
    /// Captures the requested display, or the cursor display if it is unavailable.
    /// Uses `ScreenCaptureKit` (`SCScreenshotManager`) on macOS 14+ for ~15ms GPU zero-disk capture,
    /// with automatic silent `/usr/sbin/screencapture` fallback on macOS 13.
    static func captureDisplay(
        preferredDisplayID: CGDirectDisplayID?,
        completion: @escaping (FrozenScreenSnapshot?) -> Void
    ) {
        let mouseLoc = NSEvent.mouseLocation
        let screens = NSScreen.screens
        let preferredScreen = preferredDisplayID.flatMap { id in
            screens.first(where: { displayID(for: $0) == id })
        }
        let targetScreen = preferredScreen ?? screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main
        guard let screen = targetScreen,
              let displayID = displayID(for: screen) else {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        let scale = max(screen.backingScaleFactor, 1.0)
        // Snapshot Z-order visible windows immediately at the exact trigger instant
        let windows = discoverVisibleWindows(on: displayID)

        if #available(macOS 14.0, *) {
            captureViaScreenCaptureKit(screen: screen, displayID: displayID, scale: scale, windows: windows) { snapshot in
                if let snapshot {
                    DispatchQueue.main.async { completion(snapshot) }
                } else {
                    // Graceful fallback if ScreenCaptureKit fails for any reason
                    DispatchQueue.global(qos: .userInteractive).async {
                        let fallback = captureViaScreencaptureCLI(screen: screen, displayID: displayID, scale: scale, windows: windows)
                        DispatchQueue.main.async { completion(fallback) }
                    }
                }
            }
        } else {
            DispatchQueue.global(qos: .userInteractive).async {
                let fallback = captureViaScreencaptureCLI(screen: screen, displayID: displayID, scale: scale, windows: windows)
                DispatchQueue.main.async { completion(fallback) }
            }
        }
    }

    @available(macOS 14.0, *)
    private static func captureViaScreenCaptureKit(
        screen: NSScreen,
        displayID: CGDirectDisplayID,
        scale: CGFloat,
        windows: [WindowSnapCandidate],
        completion: @escaping (FrozenScreenSnapshot?) -> Void
    ) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            guard error == nil,
                  let content,
                  let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                completion(nil)
                return
            }

            let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = max(1, Int(round(CGFloat(scDisplay.width) * scale)))
            config.height = max(1, Int(round(CGFloat(scDisplay.height) * scale)))
            config.showsCursor = false
            config.capturesAudio = false

            SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { cgImage, capError in
                guard capError == nil, let cgImage else {
                    completion(nil)
                    return
                }
                completion(FrozenScreenSnapshot(
                    screen: screen,
                    displayID: displayID,
                    image: cgImage,
                    backingScale: scale,
                    windows: windows
                ))
            }
        }
    }

    /// Silent non-interactive full-display capture fallback for macOS 13 (still produces a frozen frame!).
    private static func captureViaScreencaptureCLI(
        screen: NSScreen,
        displayID: CGDirectDisplayID,
        scale: CGFloat,
        windows: [WindowSnapCandidate]
    ) -> FrozenScreenSnapshot? {
        let tmpPath = NSTemporaryDirectory() + "pinclip_freeze_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(6)).png"
        defer { try? FileManager.default.removeItem(atPath: tmpPath) }

        let displayIndex = (NSScreen.screens.firstIndex(of: screen) ?? 0) + 1
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-x", "-D", "\(displayIndex)", "-t", "png", tmpPath]
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return nil
        }

        guard proc.terminationStatus == 0,
              let pngData = try? Data(contentsOf: URL(fileURLWithPath: tmpPath)),
              let src = CGImageSourceCreateWithData(pngData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(
                  src,
                  0,
                  [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              ) else {
            return nil
        }

        return FrozenScreenSnapshot(
            screen: screen,
            displayID: displayID,
            image: cgImage,
            backingScale: scale,
            windows: windows
        )
    }

    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(num.uint32Value)
    }

    /// Reads front-to-back Z-ordered visible windows on `displayID` in local top-left display coordinates.
    private static func discoverVisibleWindows(on displayID: CGDirectDisplayID) -> [WindowSnapCandidate] {
        let displayBounds = CGDisplayBounds(displayID)
        let selfPid = ProcessInfo.processInfo.processIdentifier

        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        var candidates: [WindowSnapCandidate] = []
        candidates.reserveCapacity(rawList.count)

        let ignoredSystemBundles: Set<String> = [
            "com.apple.dock",
            "com.apple.notificationcenterui",
            "com.apple.WindowManager",
            "com.apple.wallpaper.agent"
        ]
        var bundleCache: [Int32: String] = [:]

        for info in rawList {
            let pid = (info[kCGWindowOwnerPID as String] as? Int32) ?? 0
            if pid == selfPid {
                continue
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            // Keep normal app windows (0), floating panels (3..8), and open popups/menus (101);
            // skip macOS system shell layers (Dock=20, NotificationCenter=23, Menubar=24, Status=25)
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            if layer < 0 || layer > 101 || (layer >= 20 && layer <= 25) {
                continue
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let winRect = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }

            let clipped = winRect.intersection(displayBounds)
            if clipped.isNull || clipped.width < 24 || clipped.height < 24 {
                continue
            }

            let appName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            let title = (info[kCGWindowName as String] as? String) ?? ""

            // Locale-independent filtering of macOS invisible system shell overlays
            if appName == "Window Server" || appName == "Wallpaper" {
                continue
            }
            let bundleId: String
            if let cached = bundleCache[pid] {
                bundleId = cached
            } else {
                let resolved = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
                bundleCache[pid] = resolved
                bundleId = resolved
            }
            if ignoredSystemBundles.contains(bundleId) {
                continue
            }
            // Guard against any other non-normal-layer transparent fullscreen backdrop
            if layer != 0 && clipped.width >= displayBounds.width * 0.85 && clipped.height >= displayBounds.height * 0.85 {
                continue
            }

            let localRect = CGRect(
                x: clipped.origin.x - displayBounds.origin.x,
                y: clipped.origin.y - displayBounds.origin.y,
                width: clipped.width,
                height: clipped.height
            )
            candidates.append(WindowSnapCandidate(rect: localRect, appName: appName, windowTitle: title))
        }

        return candidates
    }

    private static func pixelRect(image: CGImage, localRect: CGRect, viewSize: CGSize) -> CGRect? {
        guard viewSize.width > 0, viewSize.height > 0 else { return nil }
        let scaleX = CGFloat(image.width) / viewSize.width
        let scaleY = CGFloat(image.height) / viewSize.height
        let raw = CGRect(
            x: floor(localRect.minX * scaleX),
            y: floor(localRect.minY * scaleY),
            width: round(localRect.width * scaleX),
            height: round(localRect.height * scaleY)
        )
        let rect = raw.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return !rect.isNull && rect.width >= 4 && rect.height >= 4 ? rect : nil
    }

    static func privacyPixels(from image: CGImage, localRect: CGRect, viewSize: CGSize) -> PrivacyPixels? {
        guard let rect = pixelRect(image: image, localRect: localRect, viewSize: viewSize),
              let cropped = image.cropping(to: rect) else { return nil }
        let width = cropped.width
        let height = cropped.height
        let stride = width * 4
        var data = Data(count: stride * height)
        let rendered = data.withUnsafeMutableBytes { buffer -> Bool in
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo
            ) else { return false }
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }
        return PrivacyPixels(data: data, width: UInt32(width), height: UInt32(height))
    }

    /// Crops the frozen screenshot, composites any annotations at full resolution, and writes a PNG.
    static func exportCroppedPNG(
        from snapshot: FrozenScreenSnapshot,
        localRect: CGRect,
        viewSize: CGSize,
        annotations: [AnnotationItem] = [],
        mosaicImage: CGImage? = nil,
        beautify: Bool = false,
        beautifyPreset: BeautifyPreset = .aurora
    ) -> String? {
        let image = snapshot.image
        let backingScale = snapshot.backingScale
        guard let pixelRect = Self.pixelRect(image: image, localRect: localRect, viewSize: viewSize),
              let croppedBase = image.cropping(to: pixelRect) else { return nil }
        let scaleX = CGFloat(image.width) / viewSize.width
        let scaleY = CGFloat(image.height) / viewSize.height

        let annotatedImage: CGImage
        if annotations.isEmpty {
            annotatedImage = croppedBase
        } else {
            let outW = croppedBase.width
            let outH = croppedBase.height
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return nil
            }

            // Draw cropped Retina base image in bottom-left CG coordinates
            ctx.draw(croppedBase, in: CGRect(x: 0, y: 0, width: outW, height: outH))

            // Transform into flipped top-left overlay view-point space shifted by cropped pixel origin
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(outH))
            ctx.scaleBy(x: 1, y: -1)
            ctx.scaleBy(x: scaleX, y: scaleY)
            ctx.translateBy(x: -pixelRect.minX / scaleX, y: -pixelRect.minY / scaleY)

            let viewBounds = CGRect(origin: .zero, size: viewSize)
            let cropViewBounds = CGRect(
                x: pixelRect.minX / scaleX,
                y: pixelRect.minY / scaleY,
                width: pixelRect.width / scaleX,
                height: pixelRect.height / scaleY
            )
            let needsMosaic = annotations.contains {
                if case .mosaic = $0 { return true }
                if case .redaction(_, solid: false) = $0 { return true }
                return false
            }
            let resolvedMosaic = mosaicImage ?? (needsMosaic ? AnnotationRenderer.makeMosaicImage(from: image) : nil)
            guard !needsMosaic || resolvedMosaic != nil else { return nil }

            AnnotationRenderer.drawAll(
                annotations,
                in: ctx,
                canvasBounds: cropViewBounds,
                mosaicImage: resolvedMosaic,
                mosaicBounds: viewBounds
            )
            ctx.restoreGState()

            guard let composite = ctx.makeImage() else { return nil }
            annotatedImage = composite
        }

        let finalImage: CGImage
        if beautify, let beautified = AnnotationRenderer.beautifyImage(annotatedImage, backingScale: backingScale, preset: beautifyPreset) {
            finalImage = beautified
        } else {
            finalImage = annotatedImage
        }

        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("pinclip_cap_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(6)).png")

        guard let dest = CGImageDestinationCreateWithURL(tmpURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        // Embed Retina 144 DPI metadata when backingScale == 2 so PNG viewers & PinWindow read exact logical size
        let dpi = 72.0 * Double(backingScale)
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        CGImageDestinationAddImage(dest, finalImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: tmpURL)
            return nil
        }
        return tmpURL.path
    }
}
