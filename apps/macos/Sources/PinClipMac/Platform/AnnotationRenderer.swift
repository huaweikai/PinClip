import AppKit
import CoreGraphics
import Foundation

/// Pure CoreGraphics annotation renderer shared by the inline frozen screenshot overlay
/// and offscreen Retina PNG export. All coordinates are in flipped (top-left origin) space.
enum AnnotationRenderer {
    /// Generates a tiny downsampled `CGImage` (~25-150 KB instead of 40-60 MB full-screen)
    /// using pure CoreGraphics — avoiding CoreImage/Metal framework residency entirely.
    /// Drawn back with `.none` interpolation to produce crisp pixel-block mosaic strokes.
    static func makeMosaicImage(from sourceImage: CGImage, blockScale: Double? = nil) -> CGImage? {
        let srcW = sourceImage.width
        let srcH = sourceImage.height
        guard srcW > 0, srcH > 0 else { return nil }

        let autoScale = max(14.0, min(Double(srcW), Double(srcH)) / 65.0)
        let block = max(2.0, blockScale ?? autoScale)
        let smallW = max(1, Int(round(Double(srcW) / block)))
        let smallH = max(1, Int(round(Double(srcH) / block)))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: smallW,
            height: smallH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(sourceImage, in: CGRect(x: 0, y: 0, width: smallW, height: smallH))
        return ctx.makeImage()
    }

    /// Draws a single `AnnotationItem` into a flipped (top-left origin) CoreGraphics context.
    /// - Parameters:
    ///   - item: The annotation item whose coordinates are in the context's current user space.
    ///   - ctx: Flipped top-left `CGContext`.
    ///   - mosaicImage: Pre-pixelated image covering `mosaicBounds` (only required for `.mosaic`).
    ///   - mosaicBounds: The rect in current user space corresponding to `mosaicImage`.
    static func draw(
        _ item: AnnotationItem,
        in ctx: CGContext,
        mosaicImage: CGImage?,
        mosaicBounds: CGRect
    ) {
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch item {
        case .rect(let rect, let color, let lineWidth):
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.stroke(rect.standardized)

        case .arrow(let start, let end, let color, let lineWidth):
            let dx = end.x - start.x
            let dy = end.y - start.y
            let length = hypot(dx, dy)
            guard length > 2 else { break }

            let headLen = max(lineWidth * 4.2, 14)
            let headAngle: CGFloat = .pi / 6.5
            let angle = atan2(dy, dx)
            let shaftEnd = CGPoint(
                x: end.x - cos(angle) * (headLen * 0.72),
                y: end.y - sin(angle) * (headLen * 0.72)
            )

            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.move(to: start)
            ctx.addLine(to: shaftEnd)
            ctx.strokePath()

            let p1 = CGPoint(
                x: end.x - headLen * cos(angle - headAngle),
                y: end.y - headLen * sin(angle - headAngle)
            )
            let p2 = CGPoint(
                x: end.x - headLen * cos(angle + headAngle),
                y: end.y - headLen * sin(angle + headAngle)
            )
            ctx.setFillColor(color.cgColor)
            ctx.beginPath()
            ctx.move(to: end)
            ctx.addLine(to: p1)
            ctx.addLine(to: p2)
            ctx.closePath()
            ctx.fillPath()

        case .pen(let points, let color, let lineWidth):
            guard points.count >= 2 else { break }
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.move(to: points[0])
            for pt in points.dropFirst() {
                ctx.addLine(to: pt)
            }
            ctx.strokePath()

        case .mosaic(let points, let brushWidth):
            guard points.count >= 2, let mosaicImage else { break }
            let path = CGMutablePath()
            path.move(to: points[0])
            for pt in points.dropFirst() {
                path.addLine(to: pt)
            }
            let stroked = path.copy(
                strokingWithWidth: brushWidth,
                lineCap: .round,
                lineJoin: .round,
                miterLimit: 4
            )
            ctx.addPath(stroked)
            ctx.clip()
            // Flip back and draw tiny mosaic image with nearest-neighbor scaling for crisp pixel blocks
            ctx.interpolationQuality = .none
            ctx.translateBy(x: 0, y: mosaicBounds.minY + mosaicBounds.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(mosaicImage, in: mosaicBounds)

        case .text(let origin, let string, let color, let fontSize):
            guard !string.isEmpty else { break }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: color,
                .strokeColor: NSColor.black.withAlphaComponent(0.55),
                .strokeWidth: -2.0
            ]
            NSGraphicsContext.saveGraphicsState()
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.current = nsCtx
            (string as NSString).draw(at: origin, withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
        }

        ctx.restoreGState()
    }
}
