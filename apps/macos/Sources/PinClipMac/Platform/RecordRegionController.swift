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

/// Pure-AppKit floating Region Recording HUD for the built-in short-lived `pinclip-recorder` helper.
/// Uses two lightweight borderless NSPanels:
/// - `framePanel`: click-through border drawn 3pt outside the captured screen rect (never captured in video)
///   plus an inner clipped `RecordAnnotationCanvasView` for live recording annotations (laser/pen/arrow/rect).
/// - `controlPanel`: compact interactive floating pill for MP4/GIF, FPS, resolution cap, cursor toggle, Start,
///   Timer, live annotation tools, quick clear, Stop, and Cancel.
final class RecordRegionController {
    private static let resolutionCaps: [UInt32] = [0, 1920, 1280] // Original, 1080p, 720p
    private static let drawColors: [NSColor] = [
        NSColor(srgbRed: 0.937, green: 0.267, blue: 0.267, alpha: 1), // Red
        NSColor(srgbRed: 0.980, green: 0.800, blue: 0.082, alpha: 1), // Amber
        NSColor(srgbRed: 0.220, green: 0.741, blue: 0.973, alpha: 1), // Sky Blue
    ]

    private static let readyBarWidth: CGFloat = 508
    private static let recCollapsedBarWidth: CGFloat = 370
    private static let recCollapsedQuickClearBarWidth: CGFloat = 398
    private static let recExpandedBarWidth: CGFloat = 602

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
    private let mp4Button = NSButton()
    private let gifButton = NSButton()
    private let fpsButton = NSButton()
    private let resButton = NSButton()
    private let cursorButton = NSButton()
    private let sizeLabel = NSTextField(labelWithString: "")
    private let startButton = NSButton()
    private let cancelReadyButton = NSButton()

    private let recRow = NSView()
    private let recDot = NSView()
    private let timerLabel = NSTextField(labelWithString: "00:00")
    private let formatBadge = NSTextField(labelWithString: "MP4 · 30fps")
    private let annotateToggleButton = NSButton()
    private let quickClearButton = NSButton()
    private let annotateToolsRow = NSView()
    private let laserToolButton = NSButton()
    private let penToolButton = NSButton()
    private let arrowToolButton = NSButton()
    private let rectToolButton = NSButton()
    private var colorSwatchButtons: [NSButton] = []
    private let undoDrawButton = NSButton()
    private let clearDrawButton = NSButton()
    private let recActionDivider = NSView()
    private let stopButton = NSButton()
    private let cancelRecButton = NSButton()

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
    private var startDate: Date?
    private var tickTimer: Timer?
    private var dotDim = false
    private var keyMonitor: Any?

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

        // 1. Click-through recording region frame drawn 3pt OUTSIDE the capture rect
        let pad: CGFloat = 3
        let outerRect = appKitRect.insetBy(dx: -pad, dy: -pad)
        let fPanel = RecordFrameOverlayPanel(
            contentRect: outerRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        fPanel.level = .floating
        fPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        fPanel.backgroundColor = .clear
        fPanel.isOpaque = false
        fPanel.hasShadow = false
        fPanel.ignoresMouseEvents = true

        let borderView = NSView(frame: NSRect(origin: .zero, size: outerRect.size))
        borderView.wantsLayer = true
        borderView.layer?.borderWidth = 2
        borderView.layer?.cornerRadius = 3
        borderView.layer?.borderColor = NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 1).cgColor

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
            contentRect: NSRect(x: 0, y: 0, width: Self.readyBarWidth, height: 38),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        cPanel.level = .statusBar
        cPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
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
        positionControlPanel(width: Self.readyBarWidth)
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
        if cancelIfRecording && isRecording {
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
        let host = NSView(frame: NSRect(x: 0, y: 0, width: Self.readyBarWidth, height: 38))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor(srgbRed: 0.078, green: 0.094, blue: 0.129, alpha: 0.93).cgColor
        host.layer?.cornerRadius = 10
        host.layer?.cornerCurve = .continuous
        host.layer?.borderWidth = 1
        host.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        controlPanel.contentView = host

        // Ready row
        readyRow.frame = host.bounds
        readyRow.autoresizingMask = [.width, .height]
        host.addSubview(readyRow)

        let fmtTrack = NSView(frame: NSRect(x: 8, y: 6, width: 84, height: 26))
        fmtTrack.wantsLayer = true
        fmtTrack.layer?.cornerRadius = 6
        fmtTrack.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
        readyRow.addSubview(fmtTrack)

        configureChip(mp4Button, title: locale.str(L10n.Record.formatMp4), frame: NSRect(x: 2, y: 2, width: 40, height: 22), action: #selector(tapMp4))
        configureChip(gifButton, title: locale.str(L10n.Record.formatGif), frame: NSRect(x: 42, y: 2, width: 40, height: 22), action: #selector(tapGif))
        fmtTrack.addSubview(mp4Button)
        fmtTrack.addSubview(gifButton)

        configureOptionPill(fpsButton, frame: NSRect(x: 98, y: 6, width: 52, height: 26), tooltip: locale.str(L10n.Record.fpsTooltip), action: #selector(tapFps))
        readyRow.addSubview(fpsButton)

        configureOptionPill(resButton, frame: NSRect(x: 156, y: 6, width: 58, height: 26), tooltip: locale.str(L10n.Record.resTooltip), action: #selector(tapResolution))
        readyRow.addSubview(resButton)

        configureOptionPill(cursorButton, frame: NSRect(x: 220, y: 6, width: 72, height: 26), tooltip: locale.str(L10n.Record.cursorTooltip), action: #selector(tapCursor))
        cursorButton.image = NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: nil)
        cursorButton.imagePosition = .imageLeading
        cursorButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        readyRow.addSubview(cursorButton)

        sizeLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        sizeLabel.textColor = NSColor.white.withAlphaComponent(0.68)
        sizeLabel.alignment = .center
        sizeLabel.frame = NSRect(x: 298, y: 11, width: 78, height: 16)
        readyRow.addSubview(sizeLabel)

        configurePrimaryRed(startButton, title: "● \(locale.str(L10n.Record.start))", frame: NSRect(x: 382, y: 6, width: 92, height: 26), action: #selector(tapStart))
        readyRow.addSubview(startButton)

        configureCloseIcon(cancelReadyButton, frame: NSRect(x: 478, y: 6, width: 24, height: 26), action: #selector(tapCancel))
        readyRow.addSubview(cancelReadyButton)

        // Recording row (dynamically shifts trailing Stop/Cancel for Quick Clear or expanded Annotate tools)
        recRow.frame = NSRect(x: 0, y: 0, width: Self.recCollapsedBarWidth, height: 38)
        recRow.autoresizingMask = [.width, .height]
        recRow.isHidden = true
        host.addSubview(recRow)

        recDot.frame = NSRect(x: 12, y: 15, width: 8, height: 8)
        recDot.wantsLayer = true
        recDot.layer?.cornerRadius = 4
        recDot.layer?.backgroundColor = NSColor.systemRed.cgColor
        recRow.addSubview(recDot)

        timerLabel.font = .monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        timerLabel.textColor = .white
        timerLabel.frame = NSRect(x: 26, y: 10, width: 48, height: 18)
        recRow.addSubview(timerLabel)

        formatBadge.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
        formatBadge.textColor = NSColor.white.withAlphaComponent(0.88)
        formatBadge.alignment = .center
        formatBadge.wantsLayer = true
        formatBadge.layer?.cornerRadius = 4
        formatBadge.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        formatBadge.frame = NSRect(x: 78, y: 10, width: 76, height: 18)
        recRow.addSubview(formatBadge)

        recRow.addSubview(makeDivider(x: 162))

        configureOptionPill(
            annotateToggleButton,
            frame: NSRect(x: 170, y: 6, width: 64, height: 26),
            tooltip: locale.str(L10n.Record.annotateTooltip),
            action: #selector(tapAnnotateToggle)
        )
        annotateToggleButton.image = NSImage(systemSymbolName: "pencil.tip", accessibilityDescription: nil)
        annotateToggleButton.imagePosition = .imageLeading
        annotateToggleButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        recRow.addSubview(annotateToggleButton)

        // Quick Clear button shown when collapsed (click-through) if annotations remain
        configureToolIcon(
            quickClearButton,
            symbol: "trash",
            tooltip: locale.str(L10n.Record.clear),
            frame: NSRect(x: 240, y: 7, width: 24, height: 24),
            action: #selector(tapClearDraw)
        )
        quickClearButton.contentTintColor = NSColor(srgbRed: 0.988, green: 0.647, blue: 0.647, alpha: 1)
        quickClearButton.isHidden = true
        recRow.addSubview(quickClearButton)

        // Expandable live annotation tool strip
        annotateToolsRow.frame = NSRect(x: 240, y: 0, width: 232, height: 38)
        annotateToolsRow.isHidden = true
        recRow.addSubview(annotateToolsRow)

        configureToolIcon(laserToolButton, symbol: "sparkles", tooltip: "\(locale.str(L10n.Record.toolLaser)) (1)", frame: NSRect(x: 0, y: 7, width: 26, height: 24), action: #selector(tapToolLaser))
        configureToolIcon(penToolButton, symbol: "scribble", tooltip: "\(locale.str(L10n.Record.toolPen)) (2)", frame: NSRect(x: 28, y: 7, width: 26, height: 24), action: #selector(tapToolPen))
        configureToolIcon(arrowToolButton, symbol: "arrow.up.right", tooltip: "\(locale.str(L10n.Record.toolArrow)) (3)", frame: NSRect(x: 56, y: 7, width: 26, height: 24), action: #selector(tapToolArrow))
        configureToolIcon(rectToolButton, symbol: "rectangle", tooltip: "\(locale.str(L10n.Record.toolRect)) (4)", frame: NSRect(x: 84, y: 7, width: 26, height: 24), action: #selector(tapToolRect))
        annotateToolsRow.addSubview(laserToolButton)
        annotateToolsRow.addSubview(penToolButton)
        annotateToolsRow.addSubview(arrowToolButton)
        annotateToolsRow.addSubview(rectToolButton)

        annotateToolsRow.addSubview(makeDivider(x: 115, height: 14, y: 12))

        colorSwatchButtons = Self.drawColors.enumerated().map { idx, color in
            let btn = NSButton(frame: NSRect(x: 122 + CGFloat(idx) * 18, y: 12, width: 14, height: 14))
            btn.isBordered = false
            btn.title = ""
            btn.wantsLayer = true
            btn.layer?.cornerRadius = 7
            btn.layer?.backgroundColor = color.cgColor
            btn.tag = idx
            btn.target = self
            btn.action = #selector(tapDrawColor(_:))
            annotateToolsRow.addSubview(btn)
            return btn
        }

        configureToolIcon(undoDrawButton, symbol: "arrow.uturn.backward", tooltip: "\(locale.str(L10n.Record.undo)) (⌘Z)", frame: NSRect(x: 178, y: 7, width: 24, height: 24), action: #selector(tapUndoDraw))
        configureToolIcon(clearDrawButton, symbol: "trash", tooltip: "\(locale.str(L10n.Record.clear)) (C)", frame: NSRect(x: 204, y: 7, width: 24, height: 24), action: #selector(tapClearDraw))
        annotateToolsRow.addSubview(undoDrawButton)
        annotateToolsRow.addSubview(clearDrawButton)

        recActionDivider.wantsLayer = true
        recActionDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        recRow.addSubview(recActionDivider)

        configurePrimaryRed(stopButton, title: "■ \(locale.str(L10n.Record.stop))", frame: NSRect(x: 248, y: 6, width: 88, height: 26), action: #selector(tapStop))
        recRow.addSubview(stopButton)

        configureCloseIcon(cancelRecButton, frame: NSRect(x: 340, y: 6, width: 24, height: 26), action: #selector(tapCancel))
        recRow.addSubview(cancelRecButton)
    }

    private func makeDivider(x: CGFloat, height: CGFloat = 16, y: CGFloat = 11) -> NSView {
        let v = NSView(frame: NSRect(x: x, y: y, width: 1, height: height))
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        return v
    }

    private func configureChip(_ btn: NSButton, title: String, frame: NSRect, action: Selector) {
        btn.frame = frame
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 5
        btn.title = title
        btn.font = .systemFont(ofSize: 11, weight: .semibold)
        btn.target = self
        btn.action = action
    }

    private func configureOptionPill(_ btn: NSButton, frame: NSRect, tooltip: String, action: Selector) {
        btn.frame = frame
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        btn.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
        btn.toolTip = tooltip
        btn.target = self
        btn.action = action
    }

    private func configureToolIcon(_ btn: NSButton, symbol: String, tooltip: String, frame: NSRect, action: Selector) {
        btn.frame = frame
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 5
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        btn.contentTintColor = NSColor.white.withAlphaComponent(0.9)
        btn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        btn.toolTip = tooltip
        btn.target = self
        btn.action = action
    }

    private func configurePrimaryRed(_ btn: NSButton, title: String, frame: NSRect, action: Selector) {
        btn.frame = frame
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        btn.layer?.backgroundColor = NSColor(srgbRed: 0.937, green: 0.267, blue: 0.267, alpha: 1).cgColor
        btn.attributedTitle = NSAttributedString(
            string: title,
            attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)]
        )
        btn.target = self
        btn.action = action
    }

    private func configureCloseIcon(_ btn: NSButton, frame: NSRect, action: Selector) {
        btn.frame = frame
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        btn.contentTintColor = NSColor.white.withAlphaComponent(0.75)
        btn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        btn.toolTip = locale.str(L10n.Record.cancel)
        btn.target = self
        btn.action = action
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
        let activeBg = NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 1).cgColor
        mp4Button.layer?.backgroundColor = isMp4 ? activeBg : NSColor.clear.cgColor
        gifButton.layer?.backgroundColor = !isMp4 ? activeBg : NSColor.clear.cgColor
        mp4Button.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Record.formatMp4),
            attributes: [.foregroundColor: isMp4 ? NSColor.white : NSColor.white.withAlphaComponent(0.75), .font: NSFont.systemFont(ofSize: 11, weight: .semibold)]
        )
        gifButton.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Record.formatGif),
            attributes: [.foregroundColor: !isMp4 ? NSColor.white : NSColor.white.withAlphaComponent(0.75), .font: NSFont.systemFont(ofSize: 11, weight: .semibold)]
        )

        fpsButton.attributedTitle = NSAttributedString(
            string: "\(currentFps)fps",
            attributes: [.foregroundColor: NSColor.white.withAlphaComponent(0.92), .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)]
        )

        let resTitle: String
        switch resIndex {
        case 1: resTitle = locale.str(L10n.Record.res1080p)
        case 2: resTitle = locale.str(L10n.Record.res720p)
        default: resTitle = locale.str(L10n.Record.resOriginal)
        }
        resButton.attributedTitle = NSAttributedString(
            string: resTitle,
            attributes: [.foregroundColor: NSColor.white.withAlphaComponent(0.92), .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold)]
        )

        cursorButton.layer?.backgroundColor = showCursor
            ? NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 0.35).cgColor
            : NSColor.white.withAlphaComponent(0.11).cgColor
        cursorButton.contentTintColor = showCursor ? .white : NSColor.white.withAlphaComponent(0.55)
        cursorButton.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Record.cursorOn),
            attributes: [.foregroundColor: showCursor ? NSColor.white : NSColor.white.withAlphaComponent(0.55), .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold)]
        )

        let (pw, ph) = computePreviewDimensions()
        sizeLabel.stringValue = "\(pw)×\(ph)"

        let fmtStr = isMp4 ? locale.str(L10n.Record.formatMp4) : locale.str(L10n.Record.formatGif)
        formatBadge.stringValue = "\(fmtStr) · \(currentFps)fps"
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
        let activeBlue = NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 1).cgColor
        let activeToolBg = NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 0.42).cgColor
        let idleBg = NSColor.clear.cgColor

        annotateToggleButton.layer?.backgroundColor = annotateMode
            ? activeBlue
            : NSColor.white.withAlphaComponent(0.11).cgColor
        annotateToggleButton.contentTintColor = .white
        annotateToggleButton.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Record.annotate),
            attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold)]
        )

        let showQuickClear = isRecording && !annotateMode && annotationCanvas.canClear
        quickClearButton.isHidden = !showQuickClear
        annotateToolsRow.isHidden = !annotateMode

        laserToolButton.layer?.backgroundColor = (selectedDrawTool == .laser) ? activeToolBg : idleBg
        penToolButton.layer?.backgroundColor = (selectedDrawTool == .pen) ? activeToolBg : idleBg
        arrowToolButton.layer?.backgroundColor = (selectedDrawTool == .arrow) ? activeToolBg : idleBg
        rectToolButton.layer?.backgroundColor = (selectedDrawTool == .rect) ? activeToolBg : idleBg

        for (idx, btn) in colorSwatchButtons.enumerated() {
            let active = (idx == selectedDrawColorIndex)
            btn.layer?.borderWidth = active ? 2 : 1
            btn.layer?.borderColor = active ? NSColor.white.cgColor : NSColor.white.withAlphaComponent(0.35).cgColor
        }

        undoDrawButton.isEnabled = annotationCanvas.canUndo
        undoDrawButton.alphaValue = annotationCanvas.canUndo ? 1.0 : 0.35
        clearDrawButton.isEnabled = annotationCanvas.canClear
        clearDrawButton.alphaValue = annotationCanvas.canClear ? 1.0 : 0.35

        annotationCanvas.activeTool = selectedDrawTool
        annotationCanvas.activeColor = Self.drawColors[selectedDrawColorIndex]

        let trailingBaseX: CGFloat
        let targetWidth: CGFloat
        if annotateMode {
            trailingBaseX = 474
            targetWidth = Self.recExpandedBarWidth
        } else if showQuickClear {
            trailingBaseX = 270
            targetWidth = Self.recCollapsedQuickClearBarWidth
        } else {
            trailingBaseX = 242
            targetWidth = Self.recCollapsedBarWidth
        }
        recActionDivider.frame = NSRect(x: trailingBaseX, y: 11, width: 1, height: 16)
        stopButton.frame = NSRect(x: trailingBaseX + 8, y: 6, width: 88, height: 26)
        cancelRecButton.frame = NSRect(x: trailingBaseX + 100, y: 6, width: 24, height: 26)

        if isRecording && abs(lastBarWidth - targetWidth) > 0.5 {
            positionControlPanel(width: targetWidth)
        }
    }

    private func positionControlPanel(width: CGFloat) {
        lastBarWidth = width
        let height: CGFloat = 38
        var x = round(appKitRect.midX - width / 2)
        x = min(max(screenFrame.minX + 8, x), max(screenFrame.minX + 8, screenFrame.maxX - width - 8))

        let y: CGFloat
        if appKitRect.minY - 12 - height >= screenFrame.minY + 8 {
            y = appKitRect.minY - 12 - height
        } else if appKitRect.maxY + 12 + height <= screenFrame.maxY - 8 {
            y = appKitRect.maxY + 12
        } else {
            y = screenFrame.maxY - height - 16
        }

        controlPanel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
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

    @objc private func tapMp4() {
        guard !isRecording && !isBusy else { return }
        selectedFormat = "mp4"
        updateOptionsUI()
    }

    @objc private func tapGif() {
        guard !isRecording && !isBusy else { return }
        selectedFormat = "gif"
        updateOptionsUI()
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
        mp4Button.isEnabled = enabled
        gifButton.isEnabled = enabled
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
                guard let self, !self.didClose else { return }
                self.isBusy = false
                self.setReadyControlsEnabled(true)
                switch outcome {
                case .success:
                    self.isRecording = true
                    self.startDate = Date()
                    self.timerLabel.stringValue = "00:00"
                    self.frameBorderView.layer?.borderColor = NSColor.systemRed.cgColor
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
        stopButton.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Record.saving),
            attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 11, weight: .semibold)]
        )
        let clientRef = client
        let frame = screenFrame

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Result { try clientRef.stopRecorder() }
            DispatchQueue.main.async {
                guard let self else { return }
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
            guard let self, self.isRecording, let started = self.startDate else { return }
            let sec = max(0, Int(Date().timeIntervalSince(started)))
            self.timerLabel.stringValue = String(format: "%02d:%02d", sec / 60, sec % 60)
            self.dotDim.toggle()
            self.recDot.alphaValue = self.dotDim ? 0.35 : 1.0
        }
    }
}
