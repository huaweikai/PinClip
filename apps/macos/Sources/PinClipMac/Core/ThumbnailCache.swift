import AppKit
import ImageIO

/// Memory-bounded async thumbnail cache using ImageIO downsampling so SwiftUI rows
/// never decode full PNGs synchronously on the main thread.
final class ThumbnailCache {
    static let shared = ThumbnailCache()

    private let cache = NSCache<NSString, NSImage>()
    private let decodeQueue = DispatchQueue(label: "com.pinclip.thumbnail-decode", qos: .userInitiated, attributes: .concurrent)

    private init() {
        cache.countLimit = 120
        cache.totalCostLimit = 24 * 1024 * 1024 // 24 MB hard memory budget
    }

    func cachedImage(for path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    func loadThumbnail(path: String, maxPixelSize: CGFloat = 240, completion: @escaping (NSImage?) -> Void) {
        let key = path as NSString
        if let hit = cache.object(forKey: key) {
            completion(hit)
            return
        }

        decodeQueue.async { [weak self] in
            let decoded = Self.decodeDownsampled(path: path, maxPixelSize: maxPixelSize)
            if let decoded, let self {
                let cost = Self.estimatedByteCost(for: decoded)
                self.cache.setObject(decoded, forKey: key, cost: cost)
            }
            DispatchQueue.main.async {
                completion(decoded)
            }
        }
    }

    func clearAll() {
        cache.removeAllObjects()
    }

    private static func decodeDownsampled(path: String, maxPixelSize: CGFloat) -> NSImage? {
        let url = URL(fileURLWithPath: path)
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    private static func estimatedByteCost(for image: NSImage) -> Int {
        guard let rep = image.representations.first else {
            return Int(image.size.width * image.size.height * 4)
        }
        return max(rep.pixelsWide * rep.pixelsHigh * 4, 1024)
    }
}
