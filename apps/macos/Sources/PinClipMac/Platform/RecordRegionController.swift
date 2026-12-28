import AppKit
import Carbon
import QuartzCore

private enum LiveDrawTool {
    case laser
    case pen
    case arrow
    case rect
}

private final class RecordFrameOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { !ignoresMouseEvents }
    override var canBecomeMain: Bool { false }
}

/// Lightweight CoreGraphics live annotation surface embedded strictly inside the recorded region.
/// Captured natively by ScreenCaptureKit with zero encoding overhead; 100% click-through when `isDrawEnabled == false`.
/// Supports auto-fading laser pointer plus persistent pen/arrow/rect with click-to-select, drag-to-move,
/// handle resizing, and single-item Delete removal.
private final class RecordAnnotationCanvasView: NSView {
    private enum HandleKind {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
        case arrowStart, arrowEnd
    }

    private enum PersistentStroke {
        case pen(points: [CGPoint], color: NSColor)
        case arrow(start: CGPoint, end: CGPoint, color: NSColor)
        case rect(rect: CGRect, color: NSColor)

        var bounds: CGRect {
            switch self {
            case .rect(let r, _):
                return r
            case .arrow(let s, let e, _):
                return CGRect(
                    x: min(s.x, e.x),
                    y: min(s.y, e.y),
                    width: abs(e.x - s.x),
                    height: abs(e.y - s.y)
                )
            case .pen(let pts, _):
                guard let first = pts.first else { return .zero }
                var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
                for p in pts.dropFirst() {
                    if p.x < minX { minX = p.x }
                    if p.x > maxX { maxX = p.x }
                    if p.y < minY { minY = p.y }
                    if p.y > maxY { maxY = p.y }
                }
                return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            }
        }

        func handles() -> [(HandleKind, CGPoint)] {
            switch self {
            case .arrow(let s, let e, _):
                return [(.arrowStart, s), (.arrowEnd, e)]
            case .rect(let r, _):
                return [
                    (.bottomLeft, CGPoint(x: r.minX, y: r.minY)),
                    (.bottom, CGPoint(x: r.midX, y: r.minY)),
                    (.bottomRight, CGPoint(x: r.maxX, y: r.minY)),
                    (.right, CGPoint(x: r.maxX, y: r.midY)),
                    (.topRight, CGPoint(x: r.maxX, y: r.maxY)),
                    (.top, CGPoint(x: r.midX, y: r.maxY)),
                    (.topLeft, CGPoint(x: r.minX, y: r.maxY)),
                    (.left, CGPoint(x: r.minX, y: r.midY)),
                ]
            case .pen:
                let r = bounds
                return [
                    (.bottomLeft, CGPoint(x: r.minX, y: r.minY)),
                    (.bottomRight, CGPoint(x: r.maxX, y: r.minY)),
                    (.topRight, CGPoint(x: r.maxX, y: r.maxY)),
                    (.topLeft, CGPoint(x: r.minX, y: r.maxY)),
                ]
            }
        }

        func moved(dx rawDx: CGFloat, dy rawDy: CGFloat, within canvasBounds: CGRect) -> PersistentStroke {
            let b = bounds
            let dx = min(max(rawDx, canvasBounds.minX - b.minX), canvasBounds.maxX - b.maxX)
            let dy = min(max(rawDy, canvasBounds.minY - b.minY), canvasBounds.maxY - b.maxY)
            switch self {
            case .rect(let r, let color):
                return .rect(rect: r.offsetBy(dx: dx, dy: dy), color: color)
            case .arrow(let s, let e, let color):
                return .arrow(
                    start: CGPoint(x: s.x + dx, y: s.y + dy),
                    end: CGPoint(x: e.x + dx, y: e.y + dy),
                    color: color
                )
            case .pen(let pts, let color):
                return .pen(points: pts.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }, color: color)
            }
        }

        func resized(handle: HandleKind, to pt: CGPoint) -> PersistentStroke {
            switch self {
            case .arrow(let s, let e, let color):
                if handle == .arrowStart {
                    return .arrow(start: pt, end: e, color: color)
                } else {
                    return .arrow(start: s, end: pt, color: color)
                }
            case .rect(let r, let color):
                return .rect(rect: Self.applyRectHandle(r, handle: handle, to: pt), color: color)
            case .pen(let pts, let color):
                let oldB = bounds
                let nextB = Self.applyRectHandle(oldB, handle: handle, to: pt)
                let oldW = max(1.0, oldB.width)
                let oldH = max(1.0, oldB.height)
                let scaled = pts.map { p in
                    CGPoint(
                        x: nextB.minX + ((p.x - oldB.minX) / oldW) * nextB.width,
                        y: nextB.minY + ((p.y - oldB.minY) / oldH) * nextB.height
                    )
                }
                return .pen(points: scaled, color: color)
            }
        }

        private static func applyRectHandle(_ r: CGRect, handle: HandleKind, to pt: CGPoint) -> CGRect {
            var minX = r.minX
            var maxX = r.maxX
            var minY = r.minY
            var maxY = r.maxY
            switch handle {
            case .bottomLeft: minX = pt.x; minY = pt.y
            case .bottom: minY = pt.y
            case .bottomRight: maxX = pt.x; minY = pt.y
            case .right: maxX = pt.x
            case .topRight: maxX = pt.x; maxY = pt.y
            case .top: maxY = pt.y
            case .topLeft: minX = pt.x; maxY = pt.y
            case .left: minX = pt.x
            case .arrowStart, .arrowEnd: break
            }
            let nx = min(minX, maxX)
            let ny = min(minY, maxY)
            let nw = max(8.0, abs(maxX - minX))
            let nh = max(8.0, abs(maxY - minY))
            return CGRect(x: nx, y: ny, width: nw, height: nh)
        }
    }

    private enum DragMode {
        case none
        case drawing
        case moving(index: Int, startPt: CGPoint, initial: PersistentStroke)
        case resizing(index: Int, handle: HandleKind, initial: PersistentStroke)
    }

    private struct LaserStroke {
        var points: [CGPoint]
        let color: NSColor
        var finishedAt: TimeInterval?
    }

    var activeTool: LiveDrawTool = .laser {
        didSet {
            if activeTool == .laser && selectedIndex != nil {
                selectedIndex = nil
                needsDisplay = true
            }
        }
    }
    var activeColor: NSColor = NSColor(srgbRed: 0.937, green: 0.267, blue: 0.267, alpha: 1)
    var isDrawEnabled: Bool = false {
        didSet {
            if !isDrawEnabled {
                cancelInProgress()
                selectedIndex = nil
                needsDisplay = true
            }
            window?.invalidateCursorRects(for: self)
        }
    }
    var onStateChanged: (() -> Void)?
    var onRequestExitDrawMode: (() -> Void)?

    private var persistentStrokes: [PersistentStroke] = []
    private var laserStrokes: [LaserStroke] = []
    private var activePersistent: PersistentStroke?
    private var activeLaserStroke: LaserStroke?
    private var selectedIndex: Int?
    private var dragMode: DragMode = .none
    private var dragStart: CGPoint = .zero
    private var fadeTimer: Timer?

    var canUndo: Bool { !persistentStrokes.isEmpty }
    var canClear: Bool {
        !persistentStrokes.isEmpty || !laserStrokes.isEmpty || activePersistent != nil || activeLaserStroke != nil
    }
    var hasSelection: Bool {
        if let idx = selectedIndex, idx < persistentStrokes.count {
            return true
        }
        return false
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        fadeTimer?.invalidate()
        fadeTimer = nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        isDrawEnabled
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isDrawEnabled {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isDrawEnabled else { return nil }
        return super.hitTest(point)
    }

    func clearSelection() {
        guard selectedIndex != nil else { return }
        selectedIndex = nil
        needsDisplay = true
    }

    func deleteSelected() {
        guard let idx = selectedIndex, idx < persistentStrokes.count else { return }
        persistentStrokes.remove(at: idx)
        selectedIndex = nil
        dragMode = .none
        needsDisplay = true
        onStateChanged?()
    }

    func undoLast() {
        guard !persistentStrokes.isEmpty else { return }
        let removedIdx = persistentStrokes.count - 1
        persistentStrokes.removeLast()
        if selectedIndex == removedIdx {
            selectedIndex = nil
        }
        needsDisplay = true
        onStateChanged?()
    }

    func clearAll() {
        cancelInProgress()
        persistentStrokes.removeAll()
        laserStrokes.removeAll()
        selectedIndex = nil
        stopFadeTimer()
        needsDisplay = true
        onStateChanged?()
    }

    func cancelInProgress() {
        activeLaserStroke = nil
        activePersistent = nil
        dragMode = .none
        if laserStrokes.isEmpty {
            stopFadeTimer()
        }
        needsDisplay = true
    }

    private func clampPoint(_ pt: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(0, pt.x), bounds.width),
            y: min(max(0, pt.y), bounds.height)
        )
    }

    private func hitTestSelectedHandle(at pt: CGPoint) -> HandleKind? {
        guard let idx = selectedIndex, idx < persistentStrokes.count else { return nil }
        let hitRadSq: CGFloat = 9.5 * 9.5
        for (kind, hp) in persistentStrokes[idx].handles() {
            if distSq(pt, hp) <= hitRadSq {
                return kind
            }
        }
        return nil
    }

    private func hitTestStroke(at pt: CGPoint) -> Int? {
        let tol: CGFloat = 9.0
        for idx in stride(from: persistentStrokes.count - 1, through: 0, by: -1) {
            let stroke = persistentStrokes[idx]
            let isSelected = (selectedIndex == idx)
            switch stroke {
            case .rect(let r, _):
                let outer = r.insetBy(dx: -tol, dy: -tol)
                guard outer.contains(pt) else { continue }
                if isSelected { return idx }
                let inner = r.insetBy(dx: tol, dy: tol)
                if inner.isNull || inner.width <= 0 || inner.height <= 0 || !inner.contains(pt) {
                    return idx
                }
            case .arrow(let s, let e, _):
                if pointToSegmentDistSq(pt, s, e) <= tol * tol {
                    return idx
                }
            case .pen(let pts, _):
                let outer = stroke.bounds.insetBy(dx: -tol, dy: -tol)
                guard outer.contains(pt) else { continue }
                if isSelected { return idx }
                if pts.count == 1 && distSq(pt, pts[0]) <= tol * tol {
                    return idx
                }
                for i in 1..<pts.count {
                    if pointToSegmentDistSq(pt, pts[i - 1], pts[i]) <= tol * tol {
                        return idx
                    }
                }
            }
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        guard isDrawEnabled else { return }
        let pt = clampPoint(convert(event.locationInWindow, from: nil))
        dragStart = pt
        activePersistent = nil
        activeLaserStroke = nil

        if activeTool != .laser {
            if let handle = hitTestSelectedHandle(at: pt), let idx = selectedIndex, idx < persistentStrokes.count {
                dragMode = .resizing(index: idx, handle: handle, initial: persistentStrokes[idx])
                return
            }
            if let hitIdx = hitTestStroke(at: pt) {
                selectedIndex = hitIdx
                dragMode = .moving(index: hitIdx, startPt: pt, initial: persistentStrokes[hitIdx])
                needsDisplay = true
                return
            }
        }

        selectedIndex = nil
        dragMode = .drawing
        switch activeTool {
        case .laser:
            activeLaserStroke = LaserStroke(points: [pt], color: activeColor, finishedAt: nil)
        case .pen:
            activePersistent = .pen(points: [pt], color: activeColor)
        case .arrow:
            activePersistent = .arrow(start: pt, end: pt, color: activeColor)
        case .rect:
            activePersistent = .rect(rect: CGRect(origin: pt, size: .zero), color: activeColor)
        }
        needsDisplay = true
        onStateChanged?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDrawEnabled else { return }
        let pt = clampPoint(convert(event.locationInWindow, from: nil))

        switch dragMode {
        case .moving(let idx, let startPt, let initial):
            guard idx < persistentStrokes.count else { return }
            persistentStrokes[idx] = initial.moved(dx: pt.x - startPt.x, dy: pt.y - startPt.y, within: bounds)
            needsDisplay = true
            return

        case .resizing(let idx, let handle, let initial):
            guard idx < persistentStrokes.count else { return }
            persistentStrokes[idx] = initial.resized(handle: handle, to: pt)
            needsDisplay = true
            return

        case .none:
            return

        case .drawing:
            break
        }

        if var laser = activeLaserStroke {
            if let last = laser.points.last, distSq(last, pt) >= 4 {
                laser.points.append(pt)
                activeLaserStroke = laser
                needsDisplay = true
            }
            return
        }

        switch activePersistent {
        case .pen(var pts, let color):
            if let last = pts.last, distSq(last, pt) >= 4 {
                pts.append(pt)
                activePersistent = .pen(points: pts, color: color)
                needsDisplay = true
            }
        case .arrow(let start, _, let color):
            activePersistent = .arrow(start: start, end: pt, color: color)
            needsDisplay = true
        case .rect(_, let color):
            let r = CGRect(
                x: min(dragStart.x, pt.x),
                y: min(dragStart.y, pt.y),
                width: abs(pt.x - dragStart.x),
                height: abs(pt.y - dragStart.y)
            )
            activePersistent = .rect(rect: r, color: color)
            needsDisplay = true
        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDrawEnabled else { return }
        let pt = clampPoint(convert(event.locationInWindow, from: nil))
        let prevMode = dragMode
        dragMode = .none

        if case .moving = prevMode {
            needsDisplay = true
            return
        }
        if case .resizing = prevMode {
            needsDisplay = true
            return
        }

        if var laser = activeLaserStroke {
            laser.finishedAt = CACurrentMediaTime()
            activeLaserStroke = nil
            laserStrokes.append(laser)
            ensureFadeTimerRunning()
            needsDisplay = true
            onStateChanged?()
            return
        }

        if let current = activePersistent {
            activePersistent = nil
            switch current {
            case .arrow(let start, _, _) where distSq(start, pt) < 25:
                break
            case .rect(let r, _) where r.width < 4 && r.height < 4:
                break
            default:
                persistentStrokes.append(current)
            }
            needsDisplay = true
            onStateChanged?()
        }
    }

    override func rightMouseUp(with event: NSEvent) {
        guard isDrawEnabled else { return }
        cancelInProgress()
        onRequestExitDrawMode?()
    }

    private func ensureFadeTimerRunning() {
        guard fadeTimer == nil else { return }
        fadeTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tickLaserFade()
        }
    }

    private func stopFadeTimer() {
        fadeTimer?.invalidate()
        fadeTimer = nil
    }

    private func tickLaserFade() {
        let now = CACurrentMediaTime()
        let holdSec: TimeInterval = 1.10
        let fadeSec: TimeInterval = 0.45
        let before = laserStrokes.count
        laserStrokes.removeAll { stroke in
            guard let fin = stroke.finishedAt else { return false }
            return (now - fin) >= (holdSec + fadeSec)
        }
        if laserStrokes.isEmpty {
            stopFadeTimer()
        }
        if laserStrokes.count != before {
            onStateChanged?()
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)

        for stroke in persistentStrokes {
            drawPersistent(stroke, in: ctx)
        }
        if let active = activePersistent {
            drawPersistent(active, in: ctx)
        }

        let now = CACurrentMediaTime()
        let holdSec: TimeInterval = 1.10
        let fadeSec: TimeInterval = 0.45
        for laser in laserStrokes {
            let alpha: CGFloat
            if let fin = laser.finishedAt {
                let elapsed = now - fin
                if elapsed <= holdSec {
                    alpha = 1.0
                } else {
                    let t = min(1.0, max(0.0, (elapsed - holdSec) / fadeSec))
                    alpha = CGFloat(1.0 - t * t)
                }
            } else {
                alpha = 1.0
            }
            if alpha > 0.01 {
                drawLaser(points: laser.points, color: laser.color, alpha: alpha, in: ctx)
            }
        }
        if let activeLaser = activeLaserStroke {
            drawLaser(points: activeLaser.points, color: activeLaser.color, alpha: 1.0, in: ctx)
        }

        if isDrawEnabled, let selIdx = selectedIndex, selIdx < persistentStrokes.count {
            drawSelectionAdorner(for: persistentStrokes[selIdx], in: ctx)
        }
    }

    private func drawSelectionAdorner(for stroke: PersistentStroke, in ctx: CGContext) {
        let accent = NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 1).cgColor
        ctx.saveGState()
        if case .arrow = stroke {
            // Arrow uses endpoint handles only
        } else {
            let b = stroke.bounds.insetBy(dx: -3, dy: -3)
            ctx.setStrokeColor(accent)
            ctx.setLineWidth(1.2)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.stroke(b)
            ctx.setLineDash(phase: 0, lengths: [])
        }
        for (_, pt) in stroke.handles() {
            let dotRect = CGRect(x: pt.x - 4.5, y: pt.y - 4.5, width: 9, height: 9)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: dotRect)
            ctx.setStrokeColor(accent)
            ctx.setLineWidth(1.8)
            ctx.strokeEllipse(in: dotRect)
        }
        ctx.restoreGState()
    }

    private func drawPersistent(_ stroke: PersistentStroke, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        switch stroke {
        case .pen(let pts, let color):
            guard let path = buildPath(from: pts) else { break }
            ctx.addPath(path)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(3.6)
            ctx.strokePath()

        case .arrow(let start, let end, let color):
            let dx = end.x - start.x
            let dy = end.y - start.y
            let len = hypot(dx, dy)
            guard len >= 1 else { break }
            let ux = dx / len
            let uy = dy / len
            let headLen = min(15.0, max(8.0, len * 0.35))
            let halfW = headLen * 0.48
            let base = CGPoint(x: end.x - ux * headLen, y: end.y - uy * headLen)
            let px = -uy * halfW
            let py = ux * halfW

            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(3.5)
            ctx.move(to: start)
            ctx.addLine(to: CGPoint(x: base.x + ux * 2.0, y: base.y + uy * 2.0))
            ctx.strokePath()

            ctx.setFillColor(color.cgColor)
            ctx.move(to: end)
            ctx.addLine(to: CGPoint(x: base.x + px, y: base.y + py))
            ctx.addLine(to: CGPoint(x: base.x - px, y: base.y - py))
            ctx.closePath()
            ctx.fillPath()

        case .rect(let rect, let color):
            guard rect.width >= 1 || rect.height >= 1 else { break }
            let path = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)
            ctx.addPath(path)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(3.0)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawLaser(points: [CGPoint], color: NSColor, alpha: CGFloat, in ctx: CGContext) {
        guard let path = buildPath(from: points) else { return }
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        ctx.addPath(path)
        ctx.setStrokeColor(color.withAlphaComponent(0.32 * alpha).cgColor)
        ctx.setLineWidth(11.0)
        ctx.strokePath()

        ctx.addPath(path)
        ctx.setStrokeColor(color.withAlphaComponent(0.95 * alpha).cgColor)
        ctx.setLineWidth(4.2)
        ctx.strokePath()

        ctx.addPath(path)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.86 * alpha).cgColor)
        ctx.setLineWidth(1.8)
        ctx.strokePath()

        ctx.restoreGState()
    }

    private func buildPath(from points: [CGPoint]) -> CGPath? {
        guard let first = points.first else { return nil }
        let path = CGMutablePath()
        path.move(to: first)
        if points.count == 1 {
            path.addLine(to: CGPoint(x: first.x + 0.1, y: first.y + 0.1))
        } else {
            for pt in points.dropFirst() {
                path.addLine(to: pt)
            }
        }
        return path
    }

    private func distSq(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = a.x - b.x
        let dy = a.y - b.y
        return dx * dx + dy * dy
    }

    private func pointToSegmentDistSq(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let vx = b.x - a.x
        let vy = b.y - a.y
        let lenSq = vx * vx + vy * vy
        if lenSq < 1e-4 { return distSq(p, a) }
        let t = min(1.0, max(0.0, ((p.x - a.x) * vx + (p.y - a.y) * vy) / lenSq))
        let px = a.x + t * vx
        let py = a.y + t * vy
        let dx = p.x - px
        let dy = p.y - py
        return dx * dx + dy * dy
    }
}

private final class RecordColorSwatchButton: NSButton {
    private let swatchColor: NSColor
    var isSelectedSwatch: Bool = false {
        didSet { needsDisplay = true }
    }

    init(color: NSColor, tag: Int, target: AnyObject?, action: Selector?) {
        self.swatchColor = color
        super.init(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        self.isBordered = false
        self.title = ""
        self.tag = tag
        self.target = target
        self.action = action
        self.wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dotRect = bounds.insetBy(dx: 2, dy: 2)
        let dotPath = NSBezierPath(ovalIn: dotRect)
        swatchColor.setFill()
        dotPath.fill()

        if isSelectedSwatch {
            let ringPath = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
            ringPath.lineWidth = 1.8
            NSColor.white.setStroke()
            ringPath.stroke()
        } else {
            let borderPath = NSBezierPath(ovalIn: dotRect.insetBy(dx: 0.5, dy: 0.5))
            borderPath.lineWidth = 1
            DesignTokens.Theme.Capture.border.dark.setStroke()
            borderPath.stroke()
        }
    }
}

/// Pure-AppKit floating Region Recording HUD for the built-in short-lived `pinclip-recorder` helper.
/// Uses two lightweight borderless NSPanels:
/// - `framePanel`: click-through border drawn 3pt outside the captured screen rect (never captured in video)
///   plus an inner clipped `RecordAnnotationCanvasView` for live recording annotations (laser/pen/arrow/rect).
/// - `controlPanel`: compact interactive floating pill for MP4/GIF, FPS, resolution cap, cursor toggle, Start,
///   Timer, live annotation tools, quick clear, Stop, and Cancel.
final class RecordRegionController {
    private static let resolutionCaps: [UInt32] = [0, 1920, 1280] // Original, 1080p, 720p
    private static let drawColors: [NSColor] = [
        DesignTokens.annotationPalette[0], // Red
        DesignTokens.annotationPalette[1], // Amber
        DesignTokens.annotationPalette[3], // Blue
    ]

    private let client: PinClipClient
    private let locale: ThemeLocaleService
    private let screenFrame: NSRect
    private let appKitRect: NSRect
    private let quartzRect: CGRect
    private let backingScale: CGFloat
    private let onFinished: (RecorderFinishResult, NSRect) -> Void
    private let onFailed: (String, NSRect) -> Void
    private let onClose: () -> Void

    private let framePanel: RecordFrameOverlayPanel
    private let frameBorderView: NSView
    private let annotationCanvas: RecordAnnotationCanvasView
    private let controlPanel: NSPanel

    private let readyRow = NSView()
    private let formatTrack: CaptureHudSegmentedTrack
    private let fpsButton: CaptureHudButton
    private let resButton: CaptureHudButton
    private let cursorButton: CaptureHudButton
    private let readySizeDivider = CaptureHudMetrics.makeDivider()
    private let sizeLabel = CaptureHudLabel(
        font: .monospacedSystemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .medium),
        color: DesignTokens.Theme.Capture.secondary.dark,
        alignment: .center
    )
    private let readyActionDivider = CaptureHudMetrics.makeDivider()
    private let startButton: CaptureHudButton
    private let cancelReadyButton: CaptureHudButton

    private let recRow = NSView()
    private let recDot = NSView()
    private let timerLabel = CaptureHudLabel(
        text: "00:00",
        font: .monospacedSystemFont(ofSize: DesignTokens.TypeScale.mono.size, weight: .semibold),
        color: DesignTokens.Theme.Text.onAccent.dark,
        alignment: .left
    )
    private let formatBadge = CaptureHudBadge()
    private let recLeadDivider = CaptureHudMetrics.makeDivider()
    private let annotateToggleButton: CaptureHudButton
    private let quickClearButton: CaptureHudButton
    private let annotateDivider = CaptureHudMetrics.makeDivider()
    private let laserToolButton: CaptureHudButton
    private let penToolButton: CaptureHudButton
    private let arrowToolButton: CaptureHudButton
    private let rectToolButton: CaptureHudButton
    private let swatchDivider = CaptureHudMetrics.makeDivider()
    private var colorSwatchButtons: [RecordColorSwatchButton] = []
    private let editToolsDivider = CaptureHudMetrics.makeDivider()
    private let undoDrawButton: CaptureHudButton
    private let clearDrawButton: CaptureHudButton
    private let recActionDivider = CaptureHudMetrics.makeDivider()
    private let stopButton: CaptureHudButton
    private let cancelRecButton: CaptureHudButton

    private var selectedFormat: String = "mp4"
    private var mp4Fps: UInt32 = 30
    private var gifFps: UInt32 = 15
    private var resIndex: Int = 0
    private var showCursor: Bool = true
    private var annotateMode: Bool = false
    private var selectedDrawTool: LiveDrawTool = .laser
    private var selectedDrawColorIndex: Int = 0
    private var isRecording = false
    private var isBusy = false
    private var didClose = false
    private var lastBarWidth: CGFloat = 0
    private var startedAt: TimeInterval?
    private var tickTimer: Timer?
    private var dotDim = false
    private var checkingRecorder = false
    private var keyMonitor: Any?

    var isTransitioning: Bool { isBusy }

    private var currentFps: UInt32 {
        selectedFormat == "gif" ? gifFps : mp4Fps
    }

    private var currentMaxEdge: UInt32? {
        let cap = Self.resolutionCaps[resIndex]
        return cap == 0 ? nil : cap
    }

    init(
        client: PinClipClient,
        locale: ThemeLocaleService,
        screenFrame: NSRect,
        appKitRect: NSRect,
        quartzRect: CGRect,
        backingScale: CGFloat,
        onFinished: @escaping (RecorderFinishResult, NSRect) -> Void,
        onFailed: @escaping (String, NSRect) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.client = client
        self.locale = locale
        self.screenFrame = screenFrame
        self.appKitRect = appKitRect
        self.quartzRect = quartzRect
        self.backingScale = max(1.0, backingScale)
        self.onFinished = onFinished
        self.onFailed = onFailed
        self.onClose = onClose

        self.formatTrack = CaptureHudSegmentedTrack(titles: [
            locale.str(L10n.Record.formatMp4),
            locale.str(L10n.Record.formatGif)
        ])
        self.fpsButton = CaptureHudButton(
            title: "30fps",
            style: .subtle,
            font: .monospacedSystemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold),
            tooltip: locale.str(L10n.Record.fpsTooltip)
        )
        self.resButton = CaptureHudButton(
            title: locale.str(L10n.Record.resOriginal),
            style: .subtle,
            tooltip: locale.str(L10n.Record.resTooltip)
        )
        self.cursorButton = CaptureHudButton(
            title: locale.str(L10n.Record.cursorOn),
            symbol: "cursorarrow",
            style: .activeSoft,
            tooltip: locale.str(L10n.Record.cursorTooltip)
        )
        self.startButton = CaptureHudButton(
            title: locale.str(L10n.Record.start),
            symbol: "record.circle",
            style: .danger
        )
        self.cancelReadyButton = CaptureHudButton(
            symbol: "xmark",
            style: .ghost,
            iconOnly: true,
            tooltip: locale.str(L10n.Record.cancel)
        )

        self.annotateToggleButton = CaptureHudButton(
            title: locale.str(L10n.Record.annotate),
            symbol: "pencil.tip",
            style: .subtle,
            tooltip: locale.str(L10n.Record.annotateTooltip)
        )
        self.quickClearButton = CaptureHudButton(
            symbol: PinClipIcons.trash,
            style: .dangerGhost,
            iconOnly: true,
            tooltip: locale.str(L10n.Record.clear)
        )
        self.laserToolButton = CaptureHudButton(
            symbol: PinClipIcons.beautify,
            style: .ghost,
            iconOnly: true,
            tooltip: "\(locale.str(L10n.Record.toolLaser)) (1)"
        )
        self.penToolButton = CaptureHudButton(
            symbol: "scribble",
            style: .ghost,
            iconOnly: true,
            tooltip: "\(locale.str(L10n.Record.toolPen)) (2)"
        )
        self.arrowToolButton = CaptureHudButton(
            symbol: PinClipIcons.toolArrow,
            style: .ghost,
            iconOnly: true,
            tooltip: "\(locale.str(L10n.Record.toolArrow)) (3)"
        )
        self.rectToolButton = CaptureHudButton(
            symbol: PinClipIcons.toolRect,
            style: .ghost,
            iconOnly: true,
            tooltip: "\(locale.str(L10n.Record.toolRect)) (4)"
        )
        self.undoDrawButton = CaptureHudButton(
            symbol: PinClipIcons.undo,
            style: .ghost,
            iconOnly: true,
            tooltip: "\(locale.str(L10n.Record.undo)) (⌘Z)"
        )
        self.clearDrawButton = CaptureHudButton(
            symbol: PinClipIcons.trash,
            style: .dangerGhost,
            iconOnly: true,
            tooltip: "\(locale.str(L10n.Record.clear)) (C)"
        )
        self.stopButton = CaptureHudButton(
            title: locale.str(L10n.Record.stop),
            symbol: "stop.fill",
            style: .danger
        )
        self.cancelRecButton = CaptureHudButton(
            symbol: "xmark",
            style: .ghost,
            iconOnly: true,
            tooltip: locale.str(L10n.Record.cancel)
        )

        // 1. Click-through recording region frame drawn 3pt OUTSIDE the capture rect
        let pad: CGFloat = CaptureHudMetrics.frameOutset
        let outerRect = appKitRect.insetBy(dx: -pad, dy: -pad)
        let fPanel = RecordFrameOverlayPanel(
            contentRect: outerRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        fPanel.level = .floating
        fPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        fPanel.hidesOnDeactivate = false
        fPanel.isReleasedWhenClosed = false
        fPanel.backgroundColor = .clear
        fPanel.isOpaque = false
        fPanel.hasShadow = false
        fPanel.ignoresMouseEvents = true

        let borderView = NSView(frame: NSRect(origin: .zero, size: outerRect.size))
        borderView.wantsLayer = true
        borderView.layer?.borderWidth = 2
        borderView.layer?.cornerRadius = DesignTokens.Radius.captureFrame
        borderView.layer?.borderColor = DesignTokens.Theme.Capture.active.dark.cgColor

        let canvas = RecordAnnotationCanvasView(
            frame: NSRect(x: pad, y: pad, width: appKitRect.width, height: appKitRect.height)
        )
        borderView.addSubview(canvas)

        fPanel.contentView = borderView
        self.framePanel = fPanel
        self.frameBorderView = borderView
        self.annotationCanvas = canvas

        // 2. Floating interactive control pill
        let cPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: CaptureHudMetrics.barHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        cPanel.level = .statusBar
        cPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        cPanel.hidesOnDeactivate = false
        cPanel.isReleasedWhenClosed = false
        cPanel.backgroundColor = .clear
        cPanel.isOpaque = false
        cPanel.hasShadow = true
        self.controlPanel = cPanel

        canvas.onStateChanged = { [weak self] in
            self?.updateDrawControlsUI()
        }
        canvas.onRequestExitDrawMode = { [weak self] in
            guard let self, self.annotateMode else { return }
            self.setAnnotateMode(false)
        }

        setupControlBar()
        updateOptionsUI()
        updateDrawControlsUI()
        layoutControlBar()
    }

    deinit {
        closeAndCleanup(cancelIfRecording: true)
    }

    func show() {
        framePanel.orderFrontRegardless()
        controlPanel.orderFrontRegardless()
        installKeyMonitor()
    }

    func closeAndCleanup(cancelIfRecording: Bool = true) {
        guard !didClose else { return }
        didClose = true
        tickTimer?.invalidate()
        tickTimer = nil
        annotationCanvas.onStateChanged = nil
        annotationCanvas.clearAll()
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if cancelIfRecording && isRecording && !isBusy {
            isRecording = false
            client.cancelRecorder()
        }
        framePanel.orderOut(nil)
        controlPanel.orderOut(nil)
        framePanel.close()
        controlPanel.close()
        onClose()
    }

    private func setupControlBar() {
        let host = CaptureHudMetrics.makeSurfaceHost(width: 520)
        controlPanel.contentView = host

        // Ready row
        readyRow.frame = host.bounds
        readyRow.autoresizingMask = [.width, .height]
        host.addSubview(readyRow)

        formatTrack.onSelect = { [weak self] idx in
            guard let self, !self.isRecording, !self.isBusy else { return }
            self.selectedFormat = (idx == 1) ? "gif" : "mp4"
            self.updateOptionsUI()
        }
        readyRow.addSubview(formatTrack)

        fpsButton.target = self
        fpsButton.action = #selector(tapFps)
        readyRow.addSubview(fpsButton)

        resButton.target = self
        resButton.action = #selector(tapResolution)
        readyRow.addSubview(resButton)

        cursorButton.target = self
        cursorButton.action = #selector(tapCursor)
        readyRow.addSubview(cursorButton)

        readyRow.addSubview(readySizeDivider)
        readyRow.addSubview(sizeLabel)
        readyRow.addSubview(readyActionDivider)

        startButton.target = self
        startButton.action = #selector(tapStart)
        readyRow.addSubview(startButton)

        cancelReadyButton.customIconTint = DesignTokens.Theme.Capture.secondary.dark
        cancelReadyButton.target = self
        cancelReadyButton.action = #selector(tapCancel)
        readyRow.addSubview(cancelReadyButton)

        // Recording row (must match host.bounds initially so autoresizing never shrinks hit-testing bounds)
        recRow.frame = host.bounds
        recRow.autoresizingMask = [.width, .height]
        recRow.isHidden = true
        host.addSubview(recRow)

        recDot.frame = NSRect(x: 0, y: 0, width: 8, height: 8)
        recDot.wantsLayer = true
        recDot.layer?.cornerRadius = 4
        recDot.layer?.backgroundColor = DesignTokens.Theme.Status.danger.light.cgColor
        recRow.addSubview(recDot)

        recRow.addSubview(timerLabel)
        recRow.addSubview(formatBadge)
        recRow.addSubview(recLeadDivider)

        annotateToggleButton.target = self
        annotateToggleButton.action = #selector(tapAnnotateToggle)
        recRow.addSubview(annotateToggleButton)

        quickClearButton.target = self
        quickClearButton.action = #selector(tapClearDraw)
        quickClearButton.isHidden = true
        recRow.addSubview(quickClearButton)

        recRow.addSubview(annotateDivider)

        laserToolButton.target = self
        laserToolButton.action = #selector(tapToolLaser)
        recRow.addSubview(laserToolButton)

        penToolButton.target = self
        penToolButton.action = #selector(tapToolPen)
        recRow.addSubview(penToolButton)

        arrowToolButton.target = self
        arrowToolButton.action = #selector(tapToolArrow)
        recRow.addSubview(arrowToolButton)

        rectToolButton.target = self
        rectToolButton.action = #selector(tapToolRect)
        recRow.addSubview(rectToolButton)

        recRow.addSubview(swatchDivider)

        colorSwatchButtons = Self.drawColors.enumerated().map { idx, color in
            let btn = RecordColorSwatchButton(color: color, tag: idx, target: self, action: #selector(tapDrawColor(_:)))
            recRow.addSubview(btn)
            return btn
        }

        recRow.addSubview(editToolsDivider)

        undoDrawButton.target = self
        undoDrawButton.action = #selector(tapUndoDraw)
        recRow.addSubview(undoDrawButton)

        clearDrawButton.target = self
        clearDrawButton.action = #selector(tapClearDraw)
        recRow.addSubview(clearDrawButton)

        recRow.addSubview(recActionDivider)

        stopButton.target = self
        stopButton.action = #selector(tapStop)
        recRow.addSubview(stopButton)

        cancelRecButton.customIconTint = DesignTokens.Theme.Capture.secondary.dark
        cancelRecButton.target = self
        cancelRecButton.action = #selector(tapCancel)
        recRow.addSubview(cancelRecButton)
    }

    private func computePreviewDimensions() -> (Int, Int) {
        let sw = max(16, Int(round(quartzRect.width * backingScale)) & ~1)
        let sh = max(16, Int(round(quartzRect.height * backingScale)) & ~1)
        let isGif = (selectedFormat == "gif")
        let cap: Int?
        if let edge = currentMaxEdge {
            cap = isGif ? min(Int(edge), 1280) : Int(edge)
        } else if isGif {
            cap = 1080
        } else {
            cap = nil
        }
        guard let limit = cap else { return (sw, sh) }
        let longEdge = max(sw, sh)
        guard longEdge > limit else { return (sw, sh) }
        let ratio = Double(limit) / Double(longEdge)
        let ow = max(16, Int(round(Double(sw) * ratio)) & ~1)
        let oh = max(16, Int(round(Double(sh) * ratio)) & ~1)
        return (ow, oh)
    }

    private func updateOptionsUI() {
        let isMp4 = (selectedFormat == "mp4")
        formatTrack.selectedIndex = isMp4 ? 0 : 1

        fpsButton.pillTitle = "\(currentFps)fps"

        let resTitle: String
        switch resIndex {
        case 1: resTitle = locale.str(L10n.Record.res1080p)
        case 2: resTitle = locale.str(L10n.Record.res720p)
        default: resTitle = locale.str(L10n.Record.resOriginal)
        }
        resButton.pillTitle = resTitle

        cursorButton.style = showCursor ? .activeSoft : .subtle
        cursorButton.customTextColor = showCursor
            ? DesignTokens.Theme.Text.onAccent.dark
            : DesignTokens.Theme.Capture.muted.dark
        cursorButton.customIconTint = showCursor
            ? DesignTokens.Theme.Text.onAccent.dark
            : DesignTokens.Theme.Capture.muted.dark

        let (pw, ph) = computePreviewDimensions()
        sizeLabel.stringValue = "\(pw)×\(ph)"

        let fmtStr = isMp4 ? locale.str(L10n.Record.formatMp4) : locale.str(L10n.Record.formatGif)
        formatBadge.text = "\(fmtStr) · \(currentFps)fps"

        layoutControlBar()
    }

    private func setAnnotateMode(_ enabled: Bool) {
        annotateMode = enabled && isRecording
        annotationCanvas.isDrawEnabled = annotateMode
        framePanel.ignoresMouseEvents = !annotateMode
        if annotateMode {
            ThemeLocaleService.activateApp()
            framePanel.makeKeyAndOrderFront(nil)
            controlPanel.orderFrontRegardless()
        }
        updateDrawControlsUI()
    }

    private func updateDrawControlsUI() {
        annotateToggleButton.style = annotateMode ? .active : .subtle

        let showQuickClear = isRecording && !annotateMode && annotationCanvas.canClear
        quickClearButton.isHidden = !showQuickClear

        let showDrawTools = isRecording && annotateMode
        annotateDivider.isHidden = !showDrawTools
        laserToolButton.isHidden = !showDrawTools
        penToolButton.isHidden = !showDrawTools
        arrowToolButton.isHidden = !showDrawTools
        rectToolButton.isHidden = !showDrawTools
        swatchDivider.isHidden = !showDrawTools
        for (idx, btn) in colorSwatchButtons.enumerated() {
            btn.isHidden = !showDrawTools
            btn.isSelectedSwatch = (idx == selectedDrawColorIndex)
        }
        editToolsDivider.isHidden = !showDrawTools
        undoDrawButton.isHidden = !showDrawTools
        clearDrawButton.isHidden = !showDrawTools

        laserToolButton.style = (selectedDrawTool == .laser) ? .activeSoft : .ghost
        penToolButton.style = (selectedDrawTool == .pen) ? .activeSoft : .ghost
        arrowToolButton.style = (selectedDrawTool == .arrow) ? .activeSoft : .ghost
        rectToolButton.style = (selectedDrawTool == .rect) ? .activeSoft : .ghost

        undoDrawButton.isEnabled = annotationCanvas.canUndo
        clearDrawButton.isEnabled = annotationCanvas.canClear

        annotationCanvas.activeTool = selectedDrawTool
        annotationCanvas.activeColor = Self.drawColors[selectedDrawColorIndex]

        if isRecording {
            layoutControlBar()
        }
    }

    private func layoutControlBar() {
        let targetWidth = isRecording ? layoutRecRow() : layoutReadyRow()
        if abs(lastBarWidth - targetWidth) > 0.5 || controlPanel.frame.width != targetWidth {
            positionControlPanel(width: targetWidth)
        }
    }

    private func layoutReadyRow() -> CGFloat {
        let y = CaptureHudMetrics.controlY
        let h = CaptureHudMetrics.controlHeight
        let gap = CaptureHudMetrics.itemGap
        let divGap = CaptureHudMetrics.dividerGap
        var x = CaptureHudMetrics.outerPadding

        let fmtW = formatTrack.idealWidth
        formatTrack.frame = NSRect(x: x, y: y, width: fmtW, height: h)
        x += fmtW + gap

        let fpsW = max(50, fpsButton.idealWidth)
        fpsButton.frame = NSRect(x: x, y: y, width: fpsW, height: h)
        x += fpsW + gap

        let resW = max(56, resButton.idealWidth)
        resButton.frame = NSRect(x: x, y: y, width: resW, height: h)
        x += resW + gap

        let cursorW = cursorButton.idealWidth
        cursorButton.frame = NSRect(x: x, y: y, width: cursorW, height: h)
        x += cursorW + divGap

        readySizeDivider.frame = NSRect(x: x, y: CaptureHudMetrics.dividerY, width: 1, height: CaptureHudMetrics.dividerHeight)
        x += 1 + divGap

        let sizeW = max(62, sizeLabel.idealWidth)
        sizeLabel.frame = NSRect(x: x, y: y, width: sizeW, height: h)
        x += sizeW + divGap

        readyActionDivider.frame = NSRect(x: x, y: CaptureHudMetrics.dividerY, width: 1, height: CaptureHudMetrics.dividerHeight)
        x += 1 + divGap

        let startW = startButton.idealWidth
        startButton.frame = NSRect(x: x, y: y, width: startW, height: h)
        x += startW + gap

        let cancelW = cancelReadyButton.idealWidth
        cancelReadyButton.frame = NSRect(x: x, y: y, width: cancelW, height: h)
        x += cancelW + CaptureHudMetrics.outerPadding

        return x
    }

    private func layoutRecRow() -> CGFloat {
        let y = CaptureHudMetrics.controlY
        let h = CaptureHudMetrics.controlHeight
        let gap = CaptureHudMetrics.itemGap
        let tight = CaptureHudMetrics.tightGap
        let divGap = CaptureHudMetrics.dividerGap
        var x = CaptureHudMetrics.opticalLeadingPadding

        recDot.frame = NSRect(x: x, y: (CaptureHudMetrics.barHeight - 8) / 2, width: 8, height: 8)
        x += 8 + gap

        let timerW = max(42, timerLabel.idealWidth)
        timerLabel.frame = NSRect(x: x, y: y, width: timerW, height: h)
        x += timerW + DesignTokens.Space.s2

        let badgeW = formatBadge.idealWidth
        let badgeY = (CaptureHudMetrics.barHeight - CaptureHudBadge.badgeHeight) / 2
        formatBadge.frame = NSRect(x: x, y: badgeY, width: badgeW, height: CaptureHudBadge.badgeHeight)
        x += badgeW + divGap

        recLeadDivider.frame = NSRect(x: x, y: CaptureHudMetrics.dividerY, width: 1, height: CaptureHudMetrics.dividerHeight)
        x += 1 + divGap

        let annotateW = annotateToggleButton.idealWidth
        annotateToggleButton.frame = NSRect(x: x, y: y, width: annotateW, height: h)
        x += annotateW

        let showQuickClear = !quickClearButton.isHidden
        if showQuickClear {
            x += gap
            let clearW = quickClearButton.idealWidth
            quickClearButton.frame = NSRect(x: x, y: y, width: clearW, height: h)
            x += clearW
        }

        if annotateMode {
            x += divGap
            annotateDivider.frame = NSRect(x: x, y: CaptureHudMetrics.dividerY, width: 1, height: CaptureHudMetrics.dividerHeight)
            x += 1 + divGap

            for (idx, btn) in [laserToolButton, penToolButton, arrowToolButton, rectToolButton].enumerated() {
                if idx > 0 { x += tight }
                btn.frame = NSRect(x: x, y: y, width: h, height: h)
                x += h
            }

            x += divGap
            swatchDivider.frame = NSRect(x: x, y: CaptureHudMetrics.dividerY, width: 1, height: CaptureHudMetrics.dividerHeight)
            x += 1 + divGap

            let swatchSize: CGFloat = 18
            let swatchY = (CaptureHudMetrics.barHeight - swatchSize) / 2
            for (idx, btn) in colorSwatchButtons.enumerated() {
                if idx > 0 { x += DesignTokens.Space.s1 }
                btn.frame = NSRect(x: x, y: swatchY, width: swatchSize, height: swatchSize)
                x += swatchSize
            }

            x += divGap
            editToolsDivider.frame = NSRect(x: x, y: CaptureHudMetrics.dividerY, width: 1, height: CaptureHudMetrics.dividerHeight)
            x += 1 + divGap

            undoDrawButton.frame = NSRect(x: x, y: y, width: h, height: h)
            x += h + tight
            clearDrawButton.frame = NSRect(x: x, y: y, width: h, height: h)
            x += h
        }

        x += divGap
        recActionDivider.frame = NSRect(x: x, y: CaptureHudMetrics.dividerY, width: 1, height: CaptureHudMetrics.dividerHeight)
        x += 1 + divGap

        let stopW = stopButton.idealWidth
        stopButton.frame = NSRect(x: x, y: y, width: stopW, height: h)
        x += stopW + gap

        let cancelW = cancelRecButton.idealWidth
        cancelRecButton.frame = NSRect(x: x, y: y, width: cancelW, height: h)
        x += cancelW + CaptureHudMetrics.outerPadding

        return x
    }

    private func positionControlPanel(width: CGFloat) {
        let frame = CaptureHudMetrics.controlBarFrame(width: width, appKitRect: appKitRect, screenFrame: screenFrame)
        lastBarWidth = frame.width
        controlPanel.setFrame(frame, display: true)
        if let bounds = controlPanel.contentView?.bounds {
            readyRow.frame = bounds
            recRow.frame = bounds
        }
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.isBusy else { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            if self.isRecording && self.annotateMode {
                switch Int(event.keyCode) {
                case kVK_Escape:
                    if self.annotationCanvas.hasSelection {
                        self.annotationCanvas.clearSelection()
                    } else {
                        self.setAnnotateMode(false)
                    }
                    return nil
                case kVK_Delete, kVK_ForwardDelete:
                    if self.annotationCanvas.hasSelection {
                        self.annotationCanvas.deleteSelected()
                        return nil
                    }
                    return event
                case kVK_ANSI_Z where mods == .command:
                    self.annotationCanvas.undoLast()
                    return nil
                case kVK_ANSI_1 where mods.isEmpty:
                    self.selectedDrawTool = .laser
                    self.updateDrawControlsUI()
                    return nil
                case kVK_ANSI_2 where mods.isEmpty:
                    self.selectedDrawTool = .pen
                    self.updateDrawControlsUI()
                    return nil
                case kVK_ANSI_3 where mods.isEmpty:
                    self.selectedDrawTool = .arrow
                    self.updateDrawControlsUI()
                    return nil
                case kVK_ANSI_4 where mods.isEmpty:
                    self.selectedDrawTool = .rect
                    self.updateDrawControlsUI()
                    return nil
                case kVK_ANSI_C where mods.isEmpty:
                    self.annotationCanvas.clearAll()
                    return nil
                default:
                    return event
                }
            }

            switch Int(event.keyCode) {
            case kVK_Escape where !self.isRecording:
                self.tapCancel()
                return nil
            case kVK_Return, kVK_Space:
                if !self.isRecording {
                    self.tapStart()
                    return nil
                }
                return event
            default:
                return event
            }
        }
    }

    @objc private func tapFps() {
        guard !isRecording && !isBusy else { return }
        if selectedFormat == "gif" {
            gifFps = (gifFps == 15) ? 10 : 15
        } else {
            mp4Fps = (mp4Fps == 30) ? 60 : 30
        }
        updateOptionsUI()
    }

    @objc private func tapResolution() {
        guard !isRecording && !isBusy else { return }
        resIndex = (resIndex + 1) % Self.resolutionCaps.count
        updateOptionsUI()
    }

    @objc private func tapCursor() {
        guard !isRecording && !isBusy else { return }
        showCursor.toggle()
        updateOptionsUI()
    }

    @objc private func tapAnnotateToggle() {
        guard isRecording && !isBusy else { return }
        setAnnotateMode(!annotateMode)
    }

    @objc private func tapToolLaser() {
        guard isRecording else { return }
        selectedDrawTool = .laser
        updateDrawControlsUI()
    }

    @objc private func tapToolPen() {
        guard isRecording else { return }
        selectedDrawTool = .pen
        updateDrawControlsUI()
    }

    @objc private func tapToolArrow() {
        guard isRecording else { return }
        selectedDrawTool = .arrow
        updateDrawControlsUI()
    }

    @objc private func tapToolRect() {
        guard isRecording else { return }
        selectedDrawTool = .rect
        updateDrawControlsUI()
    }

    @objc private func tapDrawColor(_ sender: NSButton) {
        guard isRecording, sender.tag >= 0, sender.tag < Self.drawColors.count else { return }
        selectedDrawColorIndex = sender.tag
        updateDrawControlsUI()
    }

    @objc private func tapUndoDraw() {
        annotationCanvas.undoLast()
    }

    @objc private func tapClearDraw() {
        annotationCanvas.clearAll()
    }

    private func setReadyControlsEnabled(_ enabled: Bool) {
        startButton.isEnabled = enabled
        formatTrack.isEnabled = enabled
        fpsButton.isEnabled = enabled
        resButton.isEnabled = enabled
        cursorButton.isEnabled = enabled
    }

    @objc private func tapStart() {
        guard !isRecording && !isBusy else { return }
        isBusy = true
        setReadyControlsEnabled(false)
        let fmt = selectedFormat
        let fps = currentFps
        let maxEdge = currentMaxEdge
        let cursor = showCursor
        let scale = Double(backingScale)
        let x = Int32(round(quartzRect.minX * backingScale))
        let y = Int32(round(quartzRect.minY * backingScale))
        let w = UInt32(max(16, Int(round(quartzRect.width * backingScale))))
        let h = UInt32(max(16, Int(round(quartzRect.height * backingScale))))
        let clientRef = client

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Result {
                try clientRef.startRecorder(
                    x: x,
                    y: y,
                    width: w,
                    height: h,
                    format: fmt,
                    fps: fps,
                    scale: scale,
                    maxEdge: maxEdge,
                    showCursor: cursor
                )
            }
            DispatchQueue.main.async {
                guard let self, !self.didClose else {
                    if case .success = outcome {
                        DispatchQueue.global(qos: .utility).async { clientRef.cancelRecorder() }
                    }
                    return
                }
                self.isBusy = false
                self.setReadyControlsEnabled(true)
                switch outcome {
                case .success:
                    self.isRecording = true
                    self.startedAt = ProcessInfo.processInfo.systemUptime
                    self.timerLabel.stringValue = "00:00"
                    self.frameBorderView.layer?.borderColor = DesignTokens.Theme.Status.danger.light.cgColor
                    self.readyRow.isHidden = true
                    self.recRow.isHidden = false
                    self.setAnnotateMode(false)
                    self.startTickTimer()
                case .failure(let error):
                    let msg = error.localizedDescription
                    let frame = self.screenFrame
                    self.closeAndCleanup(cancelIfRecording: false)
                    self.onFailed(msg, frame)
                }
            }
        }
    }

    @objc private func tapStop() {
        guard isRecording && !isBusy else { return }
        isBusy = true
        setAnnotateMode(false)
        annotationCanvas.onStateChanged = nil
        annotationCanvas.clearAll()
        tickTimer?.invalidate()
        tickTimer = nil
        stopButton.isEnabled = false
        cancelRecButton.isEnabled = false
        annotateToggleButton.isEnabled = false
        quickClearButton.isHidden = true
        stopButton.symbolName = nil
        stopButton.pillTitle = locale.str(L10n.Record.saving)
        layoutControlBar()
        let clientRef = client
        let frame = screenFrame

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Result { try clientRef.stopRecorder() }
            DispatchQueue.main.async {
                guard let self, !self.didClose else { return }
                self.isRecording = false
                self.isBusy = false
                self.closeAndCleanup(cancelIfRecording: false)
                switch outcome {
                case .success(let res):
                    self.onFinished(res, frame)
                case .failure(let error):
                    self.onFailed(error.localizedDescription, frame)
                }
            }
        }
    }

    @objc private func tapCancel() {
        guard !isBusy else { return }
        closeAndCleanup(cancelIfRecording: true)
    }

    private func startTickTimer() {
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, self.isRecording, let started = self.startedAt else { return }
            let sec = max(0, Int(ProcessInfo.processInfo.systemUptime - started))
            self.timerLabel.stringValue = String(format: "%02d:%02d", sec / 60, sec % 60)
            self.dotDim.toggle()
            self.recDot.alphaValue = self.dotDim ? 0.35 : 1.0
            if !self.dotDim { self.checkRecorderStatus() }
        }
    }

    private func checkRecorderStatus() {
        guard !checkingRecorder, !isBusy else { return }
        checkingRecorder = true
        let clientRef = client
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let recording = (try? clientRef.recorderStatus())?.recording
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.checkingRecorder = false
                guard !self.didClose, self.isRecording, !self.isBusy, recording == false else { return }
                // Stop collects the helper's terminal result and releases the session.
                self.tapStop()
            }
        }
    }
}
