import AppKit
import CoreGraphics
import Foundation

enum BeautifyPreset: String, CaseIterable {
    case aurora
    case auroraDark
    case minimalLight
    case transparent

    static var lastSelected: BeautifyPreset = .aurora

    var label: L10nText {
        switch self {
        case .aurora: return L10n.Capture.beautifyPresetAurora
        case .auroraDark: return L10n.Capture.beautifyPresetDark
        case .minimalLight: return L10n.Capture.beautifyPresetMinimal
        case .transparent: return L10n.Capture.beautifyPresetTransparent
        }
    }

    func next() -> BeautifyPreset {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .aurora }
        return all[(idx + 1) % all.count]
    }
}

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

    /// Draws all annotations in proper z-order:
    /// 1. Unified spotlight dim veil (if any `.spotlight` items exist), keeping spotlight regions crisp.
    /// 2. All other annotations (rect, arrow, pen, mosaic, text, step badges) on top.
    static func drawAll(
        _ items: [AnnotationItem],
        in ctx: CGContext,
        canvasBounds: CGRect,
        mosaicImage: CGImage?,
        mosaicBounds: CGRect
    ) {
        let spotlights: [CGRect] = items.compactMap { item in
            if case .spotlight(let r) = item {
                let s = r.standardized
                return (s.width >= 2 && s.height >= 2) ? s : nil
            }
            return nil
        }

        if !spotlights.isEmpty {
            ctx.saveGState()
            let maskPath = CGMutablePath()
            maskPath.addRect(canvasBounds)
            for rect in spotlights {
                let radius = min(8, min(rect.width, rect.height) * 0.25)
                maskPath.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
            }
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.52).cgColor)
            ctx.addPath(maskPath)
            ctx.fillPath(using: .evenOdd)

            // Crisp bright hairline around each spotlight cutout
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
            ctx.setLineWidth(1.5)
            for rect in spotlights {
                let radius = min(8, min(rect.width, rect.height) * 0.25)
                let border = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
                ctx.addPath(border)
            }
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Draw highlighters before opaque strokes so markers never wash out arrows or labels.
        for item in items {
            if case .highlighter = item {
                draw(item, in: ctx, mosaicImage: mosaicImage, mosaicBounds: mosaicBounds)
            }
        }

        for item in items {
            if case .spotlight = item { continue }
            if case .highlighter = item { continue }
            if case .redaction(_, solid: true) = item { continue }
            draw(item, in: ctx, mosaicImage: mosaicImage, mosaicBounds: mosaicBounds)
        }
        // Draw opaque masks last so pixel-sampling annotations cannot reveal source pixels over them.
        for item in items {
            if case .redaction(_, solid: true) = item {
                draw(item, in: ctx, mosaicImage: nil, mosaicBounds: mosaicBounds)
            }
        }
    }

    /// Wraps a cropped screenshot in a Vivid Glass rounded-corner card with soft shadow and chosen style preset.
    static func beautifyImage(_ source: CGImage, backingScale: CGFloat, preset: BeautifyPreset = .aurora) -> CGImage? {
        let srcW = CGFloat(source.width)
        let srcH = CGFloat(source.height)
        guard srcW >= 4, srcH >= 4 else { return nil }

        let scale = max(1.0, backingScale)
        let pad = round(min(max(min(srcW, srcH) * 0.065, 24 * scale), 64 * scale))
        let outW = Int(srcW + pad * 2)
        let outH = Int(srcH + pad * 2)
        let cornerRadius = round(12 * scale)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let fullRect = CGRect(x: 0, y: 0, width: outW, height: outH)
        switch preset {
        case .aurora:
            let c1 = DesignTokens.Aurora.start.cgColor(isDark: false)
            let c2 = DesignTokens.Aurora.mid.cgColor(isDark: false)
            let c3 = DesignTokens.Aurora.end.cgColor(isDark: false)
            if let grad = CGGradient(colorsSpace: colorSpace, colors: [c1, c2, c3] as CFArray, locations: [0.0, 0.52, 1.0]) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: 0, y: CGFloat(outH)),
                    end: CGPoint(x: CGFloat(outW), y: 0),
                    options: []
                )
            }
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.74).cgColor)
            ctx.fill(fullRect)

        case .auroraDark:
            let d1 = NSColor(srgbRed: 0.059, green: 0.090, blue: 0.165, alpha: 1.0).cgColor
            let d2 = NSColor(srgbRed: 0.118, green: 0.106, blue: 0.294, alpha: 1.0).cgColor
            let d3 = NSColor(srgbRed: 0.192, green: 0.180, blue: 0.506, alpha: 1.0).cgColor
            if let grad = CGGradient(colorsSpace: colorSpace, colors: [d1, d2, d3] as CFArray, locations: [0.0, 0.55, 1.0]) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: 0, y: CGFloat(outH)),
                    end: CGPoint(x: CGFloat(outW), y: 0),
                    options: []
                )
            }

        case .minimalLight:
            let m1 = NSColor(srgbRed: 0.973, green: 0.980, blue: 0.988, alpha: 1.0).cgColor
            let m2 = NSColor(srgbRed: 0.929, green: 0.945, blue: 0.965, alpha: 1.0).cgColor
            if let grad = CGGradient(colorsSpace: colorSpace, colors: [m1, m2] as CFArray, locations: [0.0, 1.0]) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: 0, y: CGFloat(outH)),
                    end: CGPoint(x: CGFloat(outW), y: 0),
                    options: []
                )
            }

        case .transparent:
            ctx.clear(fullRect)
        }

        let imgRect = CGRect(x: pad, y: pad, width: srcW, height: srcH)
        let cardPath = CGPath(roundedRect: imgRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

        // Elevated soft drop shadow
        let shadowAlpha: CGFloat = preset == .auroraDark ? 0.48 : 0.26
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -8 * scale),
            blur: 22 * scale,
            color: NSColor.black.withAlphaComponent(shadowAlpha).cgColor
        )
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.addPath(cardPath)
        ctx.fillPath()
        ctx.restoreGState()

        // Clipped rounded screenshot
        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.clip()
        ctx.draw(source, in: imgRect)
        ctx.restoreGState()

        // Crisp hairline inner highlight border
        let borderColor: CGColor = switch preset {
        case .auroraDark: NSColor.white.withAlphaComponent(0.24).cgColor
        case .minimalLight: NSColor.black.withAlphaComponent(0.08).cgColor
        case .transparent: NSColor.white.withAlphaComponent(0.38).cgColor
        case .aurora: NSColor.white.withAlphaComponent(0.65).cgColor
        }
        ctx.saveGState()
        ctx.setStrokeColor(borderColor)
        ctx.setLineWidth(1.0 * scale)
        ctx.addPath(cardPath)
        ctx.strokePath()
        ctx.restoreGState()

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

        case .ellipse(let rect, let color, let lineWidth):
            let s = rect.standardized
            guard s.width >= 1, s.height >= 1 else { break }
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.strokeEllipse(in: s)

        case .line(let start, let end, let color, let lineWidth):
            guard hypot(end.x - start.x, end.y - start.y) > 1 else { break }
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()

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

        case .highlighter(let points, let color, let lineWidth):
            guard points.count >= 2 else { break }
            ctx.setStrokeColor(color.withAlphaComponent(0.38).cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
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

        case .redaction(let rect, let solid):
            let s = rect.standardized
            guard s.width >= 2, s.height >= 2 else { break }
            if solid {
                ctx.setFillColor(DesignTokens.Theme.Capture.privacyMask.cgColor(isDark: false))
                ctx.setShouldAntialias(false)
                let pixels = ctx.convertToDeviceSpace(s).integral
                ctx.fill(ctx.convertToUserSpace(pixels))
                break
            }
            guard let mosaicImage else { break }
            ctx.clip(to: s)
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

        case .step(let center, let number, let color, let diameter):
            let r = max(10, diameter / 2)
            let circleRect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: 1.5),
                blur: 4,
                color: NSColor.black.withAlphaComponent(0.32).cgColor
            )
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: circleRect)
            ctx.restoreGState()

            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(max(1.6, diameter * 0.075))
            ctx.strokeEllipse(in: circleRect)

            let text = "\(number)"
            let fontSize = max(11, diameter * 0.56)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold),
                .foregroundColor: NSColor.white
            ]
            let sz = (text as NSString).size(withAttributes: attrs)
            let textOrigin = CGPoint(x: center.x - sz.width / 2, y: center.y - sz.height / 2)
            NSGraphicsContext.saveGraphicsState()
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.current = nsCtx
            (text as NSString).draw(at: textOrigin, withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()

        case .spotlight(let rect):
            let s = rect.standardized
            guard s.width >= 2, s.height >= 2 else { break }
            let radius = min(8, min(s.width, s.height) * 0.25)
            let path = CGPath(roundedRect: s, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
            ctx.setLineWidth(1.5)
            ctx.addPath(path)
            ctx.strokePath()
        }

        ctx.restoreGState()
    }
}
