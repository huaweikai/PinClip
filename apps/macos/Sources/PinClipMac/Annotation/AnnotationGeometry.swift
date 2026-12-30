import AppKit

enum AnnotationResizeHandle: CaseIterable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
}

enum AnnotationGeometry {
    static func handlePoint(for handle: AnnotationResizeHandle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .top: return CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    static func hitHandle(at point: CGPoint, in rect: CGRect, radius: CGFloat) -> AnnotationResizeHandle? {
        AnnotationResizeHandle.allCases.first { handle in
            let center = handlePoint(for: handle, in: rect)
            return hypot(point.x - center.x, point.y - center.y) <= radius
        }
    }

    static func clampRectInside(_ rect: CGRect, in limit: CGRect) -> CGRect {
        let w = min(rect.width, limit.width)
        let h = min(rect.height, limit.height)
        let x = min(max(rect.minX, limit.minX), max(limit.minX, limit.maxX - w))
        let y = min(max(rect.minY, limit.minY), max(limit.minY, limit.maxY - h))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    static func moveBounds(_ rect: CGRect, by delta: CGPoint, in limit: CGRect) -> CGRect {
        func position(_ origin: CGFloat, _ distance: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            // Stroke bounds may already cross an image edge. Let them move inward without resizing or jumping.
            min(max(origin + distance, min(origin, low, high)), max(origin, low, high))
        }
        return CGRect(
            x: position(rect.minX, delta.x, limit.minX, limit.maxX - rect.width),
            y: position(rect.minY, delta.y, limit.minY, limit.maxY - rect.height),
            width: rect.width, height: rect.height
        )
    }

    static func applyAnnotationResize(initial: CGRect, handle: AnnotationResizeHandle, delta: CGPoint, limit: CGRect, minimumSize: CGFloat = DesignTokens.Space.s4) -> CGRect {
        var minX = initial.minX
        var maxX = initial.maxX
        var minY = initial.minY
        var maxY = initial.maxY

        switch handle {
        case .topLeft: minX += delta.x; minY += delta.y
        case .top: minY += delta.y
        case .topRight: maxX += delta.x; minY += delta.y
        case .right: maxX += delta.x
        case .bottomRight: maxX += delta.x; maxY += delta.y
        case .bottom: maxY += delta.y
        case .bottomLeft: minX += delta.x; maxY += delta.y
        case .left: minX += delta.x
        }

        var left = min(max(min(minX, maxX), limit.minX), limit.maxX)
        var right = min(max(max(minX, maxX), limit.minX), limit.maxX)
        var top = min(max(min(minY, maxY), limit.minY), limit.maxY)
        var bottom = min(max(max(minY, maxY), limit.minY), limit.maxY)
        let minSize = min(minimumSize, min(limit.width, limit.height))

        if right - left < minSize && handle != .top && handle != .bottom {
            if handle == .left || handle == .topLeft || handle == .bottomLeft {
                left = max(limit.minX, right - minSize)
            } else {
                right = min(limit.maxX, left + minSize)
            }
        }
        if bottom - top < minSize && handle != .left && handle != .right {
            if handle == .top || handle == .topLeft || handle == .topRight {
                top = max(limit.minY, bottom - minSize)
            } else {
                bottom = min(limit.maxY, top + minSize)
            }
        }

        return CGRect(x: left, y: top, width: max(1, right - left), height: max(1, bottom - top))
    }

    static func annotationBounds(for item: AnnotationItem) -> CGRect {
        switch item {
        case .rect(let rect, _, let lineWidth):
            return rect.standardized.insetBy(dx: -lineWidth * 0.5, dy: -lineWidth * 0.5)
        case .ellipse(let rect, _, let lineWidth):
            return rect.standardized.insetBy(dx: -lineWidth * 0.5, dy: -lineWidth * 0.5)
        case .line(let start, let end, _, let lineWidth):
            let box = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            let pad = max(6, lineWidth * 1.5)
            return box.insetBy(dx: -pad, dy: -pad)
        case .arrow(let start, let end, _, let lineWidth):
            let box = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            let pad = max(8, lineWidth * 2.4)
            return box.insetBy(dx: -pad, dy: -pad)
        case .pen(let points, _, let lineWidth):
            return boundsOfPoints(points, padding: max(2, lineWidth * 0.5)) ?? .zero
        case .highlighter(let points, _, let lineWidth):
            return boundsOfPoints(points, padding: max(4, lineWidth * 0.5)) ?? .zero
        case .mosaic(let points, let brushWidth):
            return boundsOfPoints(points, padding: max(2, brushWidth * 0.5)) ?? .zero
        case .text(let origin, let string, _, let fontSize):
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold)
            ]
            let size = (string as NSString).size(withAttributes: attrs)
            return CGRect(x: origin.x, y: origin.y, width: max(1, size.width), height: max(1, size.height))
        case .step(let center, _, _, let diameter):
            let radius = max(10, diameter / 2)
            return CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        case .spotlight(let rect):
            return rect.standardized
        case .redaction(let rect, _):
            return rect.standardized
        }
    }

    static func hits(_ item: AnnotationItem, at point: CGPoint, tolerance: CGFloat) -> Bool {
        let bounds = annotationBounds(for: item).insetBy(dx: -tolerance, dy: -tolerance)
        guard bounds.contains(point) else { return false }
        let path = CGMutablePath()
        let width: CGFloat
        switch item {
        case .rect(let rect, _, let stroke):
            path.addRect(rect)
            width = stroke
        case .ellipse(let rect, _, let stroke):
            path.addEllipse(in: rect)
            width = stroke
        case .line(let start, let end, _, let stroke), .arrow(let start, let end, _, let stroke):
            path.move(to: start)
            path.addLine(to: end)
            width = stroke
        case .pen(let points, _, let stroke), .highlighter(let points, _, let stroke), .mosaic(let points, let stroke):
            guard points.count > 1 else { return false }
            path.addLines(between: points)
            width = stroke
        case .spotlight(let rect):
            path.addRect(rect)
            width = 0
        case .text, .step, .redaction:
            return true
        }
        return path.copy(strokingWithWidth: width + tolerance * 2, lineCap: .round, lineJoin: .round, miterLimit: 4)
            .contains(point)
    }

    private static func boundsOfPoints(_ points: [CGPoint], padding: CGFloat) -> CGRect? {
        guard let first = points.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x)
            maxX = max(maxX, p.x)
            minY = min(minY, p.y)
            maxY = max(maxY, p.y)
        }
        return CGRect(
            x: minX - padding,
            y: minY - padding,
            width: max(2, maxX - minX + padding * 2),
            height: max(2, maxY - minY + padding * 2)
        )
    }

    private static func mapPoint(_ point: CGPoint, from source: CGRect, to target: CGRect) -> CGPoint {
        let sx = target.width / max(0.001, source.width)
        let sy = target.height / max(0.001, source.height)
        return CGPoint(
            x: target.minX + (point.x - source.minX) * sx,
            y: target.minY + (point.y - source.minY) * sy
        )
    }

    private static func mapRect(_ rect: CGRect, from source: CGRect, to target: CGRect) -> CGRect {
        let sx = target.width / max(0.001, source.width)
        let sy = target.height / max(0.001, source.height)
        let standardized = rect.standardized
        return CGRect(
            x: target.minX + (standardized.minX - source.minX) * sx,
            y: target.minY + (standardized.minY - source.minY) * sy,
            width: standardized.width * sx,
            height: standardized.height * sy
        )
    }

    private static func resolveUniformScale(sx: CGFloat, sy: CGFloat) -> CGFloat {
        let xChanged = abs(sx - 1.0) > 1e-4
        let yChanged = abs(sy - 1.0) > 1e-4
        if xChanged && !yChanged { return sx }
        if yChanged && !xChanged { return sy }
        return min(sx, sy)
    }

    static func transformedAnnotation(_ item: AnnotationItem, from source: CGRect, to target: CGRect, limit: CGRect) -> AnnotationItem {
        let sx = target.width / max(0.001, source.width)
        let sy = target.height / max(0.001, source.height)
        let scale = resolveUniformScale(sx: sx, sy: sy)
        switch item {
        case .rect(let rect, let color, let lineWidth):
            return .rect(mapRect(rect, from: source, to: target), color, lineWidth)
        case .ellipse(let rect, let color, let lineWidth):
            return .ellipse(mapRect(rect, from: source, to: target), color, lineWidth)
        case .line(let start, let end, let color, let lineWidth):
            return .line(
                mapPoint(start, from: source, to: target),
                mapPoint(end, from: source, to: target),
                color,
                lineWidth
            )
        case .arrow(let start, let end, let color, let lineWidth):
            return .arrow(
                mapPoint(start, from: source, to: target),
                mapPoint(end, from: source, to: target),
                color,
                lineWidth
            )
        case .pen(let points, let color, let lineWidth):
            return .pen(points.map { mapPoint($0, from: source, to: target) }, color, lineWidth)
        case .highlighter(let points, let color, let lineWidth):
            return .highlighter(points.map { mapPoint($0, from: source, to: target) }, color, max(4, lineWidth * scale))
        case .mosaic(let points, let brushWidth):
            return .mosaic(points.map { mapPoint($0, from: source, to: target) }, max(4, brushWidth * scale))
        case .text(let origin, let string, let color, let fontSize):
            let newFontSize = scale == 1 ? fontSize : min(max(fontSize * scale, 8), 160)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: newFontSize, weight: .semibold)
            ]
            let measured = (string as NSString).size(withAttributes: attrs)
            let mapped = mapPoint(origin, from: source, to: target)
            let clampedX = min(max(mapped.x, limit.minX), max(limit.minX, limit.maxX - measured.width))
            let clampedY = min(max(mapped.y, limit.minY), max(limit.minY, limit.maxY - measured.height))
            return .text(CGPoint(x: clampedX, y: clampedY), string, color, newFontSize)
        case .step(let center, let number, let color, let diameter):
            let maxDiameter = max(16, min(limit.width, limit.height))
            let newDiameter = min(max(diameter * scale, 16), maxDiameter)
            let r = newDiameter / 2
            let mapped = mapPoint(center, from: source, to: target)
            let clampedX = min(max(mapped.x, limit.minX + r), max(limit.minX + r, limit.maxX - r))
            let clampedY = min(max(mapped.y, limit.minY + r), max(limit.minY + r, limit.maxY - r))
            return .step(CGPoint(x: clampedX, y: clampedY), number, color, newDiameter)
        case .spotlight(let rect):
            return .spotlight(mapRect(rect, from: source, to: target))
        case .redaction(let rect, let solid):
            return .redaction(mapRect(rect, from: source, to: target), solid: solid)
        }
    }

    static func constrainedEllipseRect(from start: CGPoint, to end: CGPoint, in limit: CGRect, circle: Bool) -> CGRect {
        var dx = end.x - start.x
        var dy = end.y - start.y
        if circle {
            let maxSideX = dx < 0 ? (start.x - limit.minX) : (limit.maxX - start.x)
            let maxSideY = dy < 0 ? (start.y - limit.minY) : (limit.maxY - start.y)
            let side = min(max(abs(dx), abs(dy)), max(0, min(maxSideX, maxSideY)))
            dx = dx < 0 ? -side : side
            dy = dy < 0 ? -side : side
        }
        let target = CGPoint(
            x: min(max(limit.minX, start.x + dx), limit.maxX),
            y: min(max(limit.minY, start.y + dy), limit.maxY)
        )
        return CGRect(
            x: min(start.x, target.x),
            y: min(start.y, target.y),
            width: abs(target.x - start.x),
            height: abs(target.y - start.y)
        )
    }

    static func snappedLineEnd(from start: CGPoint, to end: CGPoint, in limit: CGRect) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0 else { return start }
        let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4)
        let x = cos(angle).rounded()
        let y = sin(angle).rounded()
        let maxX = x > 0 ? limit.maxX - start.x : x < 0 ? start.x - limit.minX : .infinity
        let maxY = y > 0 ? limit.maxY - start.y : y < 0 ? start.y - limit.minY : .infinity
        // Shorten along the snapped direction so hitting a boundary cannot change the angle.
        let distance = max(0, min(length / hypot(x, y), maxX, maxY))
        return CGPoint(x: start.x + x * distance, y: start.y + y * distance)
    }
}
