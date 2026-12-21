import AppKit
import QuartzCore
import SwiftUI

// MARK: - Zero-Dependency SVG Path Parser & CGPath Cache

/// Parses the subset of SVG path commands (`M/m`, `L/l`, `H/h`, `V/v`, `C/c`, `Q/q`, `Z/z`)
/// used by `shared/icons/vectors.json` into immutable `CGPath`s and caches them once.
enum PinSVGPathCache {
    private static let lock = NSLock()
    private static var cache: [String: CGPath] = [:]

    static func path(for commands: [String]) -> CGPath {
        if commands.isEmpty { return CGMutablePath() }
        let key = commands.joined(separator: " ")
        lock.lock()
        if let hit = cache[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        let built = CGMutablePath()
        for cmd in commands {
            append(svg: cmd, to: built)
        }
        let immutable = built.copy() ?? built

        lock.lock()
        cache[key] = immutable
        lock.unlock()
        return immutable
    }

    private static func append(svg: String, to path: CGMutablePath) {
        let tokens = tokenize(svg)
        var i = 0
        var cmd: Character = " "
        var cx: CGFloat = 0
        var cy: CGFloat = 0
        var sx: CGFloat = 0
        var sy: CGFloat = 0

        func nextNum() -> CGFloat? {
            guard i < tokens.count, let v = Double(tokens[i]) else { return nil }
            i += 1
            return CGFloat(v)
        }

        while i < tokens.count {
            let tok = tokens[i]
            if tok.count == 1, let ch = tok.first, ch.isLetter {
                cmd = ch
                i += 1
                if cmd == "Z" || cmd == "z" {
                    path.closeSubpath()
                    cx = sx
                    cy = sy
                    continue
                }
            }

            switch cmd {
            case "M", "m":
                guard let x = nextNum(), let y = nextNum() else { return }
                let nx = cmd == "m" ? cx + x : x
                let ny = cmd == "m" ? cy + y : y
                path.move(to: CGPoint(x: nx, y: ny))
                cx = nx; cy = ny; sx = nx; sy = ny
                // Subsequent coordinate pairs after M/m are implicit L/l.
                cmd = cmd == "m" ? "l" : "L"
            case "L", "l":
                guard let x = nextNum(), let y = nextNum() else { return }
                let nx = cmd == "l" ? cx + x : x
                let ny = cmd == "l" ? cy + y : y
                path.addLine(to: CGPoint(x: nx, y: ny))
                cx = nx; cy = ny
            case "H", "h":
                guard let x = nextNum() else { return }
                let nx = cmd == "h" ? cx + x : x
                path.addLine(to: CGPoint(x: nx, y: cy))
                cx = nx
            case "V", "v":
                guard let y = nextNum() else { return }
                let ny = cmd == "v" ? cy + y : y
                path.addLine(to: CGPoint(x: cx, y: ny))
                cy = ny
            case "C", "c":
                guard let x1 = nextNum(), let y1 = nextNum(),
                      let x2 = nextNum(), let y2 = nextNum(),
                      let x = nextNum(), let y = nextNum() else { return }
                let isRel = cmd == "c"
                let p1 = CGPoint(x: isRel ? cx + x1 : x1, y: isRel ? cy + y1 : y1)
                let p2 = CGPoint(x: isRel ? cx + x2 : x2, y: isRel ? cy + y2 : y2)
                let p = CGPoint(x: isRel ? cx + x : x, y: isRel ? cy + y : y)
                path.addCurve(to: p, control1: p1, control2: p2)
                cx = p.x; cy = p.y
            case "Q", "q":
                guard let x1 = nextNum(), let y1 = nextNum(),
                      let x = nextNum(), let y = nextNum() else { return }
                let isRel = cmd == "q"
                let cp = CGPoint(x: isRel ? cx + x1 : x1, y: isRel ? cy + y1 : y1)
                let p = CGPoint(x: isRel ? cx + x : x, y: isRel ? cy + y : y)
                path.addQuadCurve(to: p, control: cp)
                cx = p.x; cy = p.y
            case "Z", "z":
                path.closeSubpath()
                cx = sx; cy = sy
            default:
                i += 1
            }
        }
    }

    private static func tokenize(_ s: String) -> [String] {
        var result: [String] = []
        var buf = ""
        for ch in s {
            if ch.isLetter {
                if !buf.isEmpty { result.append(buf); buf.removeAll(keepingCapacity: true) }
                result.append(String(ch))
            } else if ch == " " || ch == "," || ch == "\t" || ch == "\n" {
                if !buf.isEmpty { result.append(buf); buf.removeAll(keepingCapacity: true) }
            } else if ch == "-" && !buf.isEmpty {
                result.append(buf)
                buf = "-"
            } else {
                buf.append(ch)
            }
        }
        if !buf.isEmpty { result.append(buf) }
        return result
    }
}

// MARK: - Resolution-Independent Template NSImage Renderer (Menu Bar Brand Icon)

enum PinVectorIconRenderer {
    /// Renders PinClip's official clipboard + pushpin silhouette as a crisp macOS menu bar template icon.
    static func menuBarTemplateImage(pointSize: CGFloat = 18) -> NSImage {
        templateImage(for: PinVectorIcons.brandMenubar, size: NSSize(width: pointSize, height: pointSize))
    }

    static func templateImage(for spec: PinVectorIconSpec, size: NSSize) -> NSImage {
        let img = NSImage(size: size, flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let scale = min(rect.width, rect.height) / spec.viewBox
            let offsetX = (rect.width - spec.viewBox * scale) * 0.5
            let offsetY = (rect.height - spec.viewBox * scale) * 0.5

            ctx.saveGState()
            ctx.translateBy(x: offsetX, y: offsetY)
            ctx.scaleBy(x: scale, y: scale)
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setLineWidth(spec.strokeWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            if !spec.basePaths.isEmpty {
                ctx.addPath(PinSVGPathCache.path(for: spec.basePaths))
                ctx.strokePath()
            }
            if !spec.accentPaths.isEmpty {
                let accent = PinSVGPathCache.path(for: spec.accentPaths)
                ctx.addPath(accent)
                if spec.filledAccent {
                    ctx.fillPath()
                } else {
                    ctx.strokePath()
                }
            }
            ctx.restoreGState()
            return true
        }
        img.isTemplate = true
        return img
    }
}

// MARK: - AppKit Pure-CALayer Animated Icon Button (120fps NSTableView-Safe)

/// Pure AppKit icon button backed by two `CAShapeLayer`s (`base` + `accent`),
/// hover pill background, press spring compression, and per-action multi-part micro-animations.
/// Designed for `NSTableView` reused cells (zero SwiftUI overhead, zero leaks).
final class PinAppKitIconButton: NSView {
    var onTap: (() -> Void)?

    private var spec: PinVectorIconSpec
    private var iconSize: CGFloat
    private var restingTint: NSColor
    private var hoverTint: NSColor
    private var hoverBackground: ThemeColor
    private var activeBackground: ThemeColor?

    private let pillLayer = CALayer()
    private let iconRootLayer = CALayer()
    private let baseLayer = CAShapeLayer()
    private let accentLayer = CAShapeLayer()

    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false

    override var isFlipped: Bool { true }

    init(
        spec: PinVectorIconSpec,
        iconSize: CGFloat = 13.5,
        restingTint: NSColor = DesignTokens.Theme.Text.secondary.dynamic,
        hoverTint: NSColor = DesignTokens.Theme.Text.primary.dynamic,
        hoverBackground: ThemeColor = DesignTokens.Theme.Card.hover,
        activeBackground: ThemeColor? = nil
    ) {
        self.spec = spec
        self.iconSize = iconSize
        self.restingTint = restingTint
        self.hoverTint = hoverTint
        self.hoverBackground = hoverBackground
        self.activeBackground = activeBackground
        super.init(frame: .zero)
        setupLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func setupLayers() {
        wantsLayer = true
        guard let root = layer else { return }
        root.masksToBounds = false

        pillLayer.cornerRadius = 6
        pillLayer.cornerCurve = .continuous
        pillLayer.opacity = 0
        root.addSublayer(pillLayer)

        iconRootLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        root.addSublayer(iconRootLayer)

        for shape in [baseLayer, accentLayer] {
            shape.fillColor = nil
            shape.lineCap = .round
            shape.lineJoin = .round
            shape.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            iconRootLayer.addSublayer(shape)
        }

        applySpecPaths()
        applyColors()
    }

    func update(
        spec: PinVectorIconSpec? = nil,
        restingTint: NSColor? = nil,
        hoverTint: NSColor? = nil,
        hoverBackground: ThemeColor? = nil,
        activeBackground: ThemeColor? = nil
    ) {
        if let spec, spec != self.spec {
            self.spec = spec
            applySpecPaths()
        }
        if let restingTint { self.restingTint = restingTint }
        if let hoverTint { self.hoverTint = hoverTint }
        if let hoverBackground { self.hoverBackground = hoverBackground }
        self.activeBackground = activeBackground
        applyColors()
    }

    func resetAnimations() {
        isHovered = false
        isPressed = false
        pillLayer.removeAllAnimations()
        iconRootLayer.removeAllAnimations()
        baseLayer.removeAllAnimations()
        accentLayer.removeAllAnimations()
        iconRootLayer.transform = CATransform3DIdentity
        baseLayer.transform = CATransform3DIdentity
        accentLayer.transform = CATransform3DIdentity
        applyColors()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        pillLayer.frame = bounds
        let iconFrame = CGRect(
            x: (bounds.width - iconSize) * 0.5,
            y: (bounds.height - iconSize) * 0.5,
            width: iconSize,
            height: iconSize
        )
        iconRootLayer.bounds = CGRect(origin: .zero, size: iconFrame.size)
        iconRootLayer.position = CGPoint(x: iconFrame.midX, y: iconFrame.midY)

        for shape in [baseLayer, accentLayer] {
            shape.bounds = iconRootLayer.bounds
            shape.position = CGPoint(x: iconSize * 0.5, y: iconSize * 0.5)
        }
        applySpecPaths()
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isHovered else { return }
        isHovered = true
        applyColors(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        guard isHovered || isPressed else { return }
        isHovered = false
        if isPressed {
            isPressed = false
            animatePress(down: false)
        }
        applyColors(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        animatePress(down: true)
        // Track until mouseUp so clicks feel responsive inside NSTableView without hijacking row clicks.
        guard let window else { return }
        while true {
            guard let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) else { break }
            let pt = convert(next.locationInWindow, from: nil)
            let inside = bounds.contains(pt)
            if next.type == .leftMouseDragged {
                if inside != isPressed {
                    isPressed = inside
                    animatePress(down: inside)
                }
            } else {
                isPressed = false
                animatePress(down: false)
                if inside {
                    playClickAnimation()
                    PinMotion.haptic(.generic)
                    onTap?()
                }
                break
            }
        }
    }

    private func applySpecPaths() {
        let scale = iconSize / max(1, spec.viewBox)
        var t = CGAffineTransform(scaleX: scale, y: scale)
        let scaledStroke = spec.strokeWidth * scale

        let rawBase = PinSVGPathCache.path(for: spec.basePaths)
        let rawAccent = PinSVGPathCache.path(for: spec.accentPaths)

        baseLayer.path = rawBase.copy(using: &t)
        baseLayer.lineWidth = scaledStroke
        baseLayer.fillColor = nil

        accentLayer.path = rawAccent.copy(using: &t)
        accentLayer.lineWidth = spec.filledAccent ? 0 : scaledStroke
    }

    private func applyColors(animated: Bool = false) {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        let activeTint = isHovered ? hoverTint : restingTint
        var resolvedTint: CGColor = activeTint.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedTint = activeTint.cgColor
        }

        let targetBg: CGColor
        let targetBgOpacity: Float
        if isHovered {
            targetBg = hoverBackground.cgColor(isDark: isDark)
            targetBgOpacity = 1.0
        } else if let activeBg = activeBackground {
            targetBg = activeBg.cgColor(isDark: isDark)
            targetBgOpacity = 1.0
        } else {
            targetBg = hoverBackground.cgColor(isDark: isDark)
            targetBgOpacity = 0.0
        }

        let doAnimate = animated && PinMotion.allowsFade
        CATransaction.begin()
        CATransaction.setDisableActions(!doAnimate)
        CATransaction.setAnimationDuration(DesignTokens.Motion.Duration.instant)

        pillLayer.backgroundColor = targetBg
        pillLayer.opacity = targetBgOpacity

        baseLayer.strokeColor = resolvedTint
        if spec.filledAccent {
            accentLayer.fillColor = resolvedTint
            accentLayer.strokeColor = nil
        } else {
            accentLayer.fillColor = nil
            accentLayer.strokeColor = resolvedTint
        }
        CATransaction.commit()
    }

    private func animatePress(down: Bool) {
        guard PinMotion.allowsTransform else { return }
        let target = down ? CATransform3DMakeScale(0.84, 0.84, 1) : CATransform3DIdentity
        if down {
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = iconRootLayer.presentation()?.transform ?? iconRootLayer.transform
            anim.toValue = target
            anim.duration = DesignTokens.Motion.Duration.instant
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            iconRootLayer.transform = target
            iconRootLayer.add(anim, forKey: "pin.press")
        } else {
            let spring = PinMotion.springAnimation(
                DesignTokens.Motion.Spring.bouncy,
                keyPath: "transform",
                from: iconRootLayer.presentation()?.transform ?? iconRootLayer.transform,
                to: target
            )
            iconRootLayer.transform = target
            iconRootLayer.add(spring, forKey: "pin.press")
        }
    }

    /// Plays the semantic multi-part click animation on `baseLayer` / `accentLayer` / `iconRootLayer`.
    func playClickAnimation() {
        guard PinMotion.allowsTransform else { return }
        let dur = DesignTokens.Motion.Duration.normal

        switch spec.motion {
        case .copy:
            addKeyframe(to: accentLayer, keyPath: "transform.translation.x", values: [0, 1.8, -0.4, 0], duration: dur)
            addKeyframe(to: accentLayer, keyPath: "transform.translation.y", values: [0, -1.8, 0.4, 0], duration: dur)
            addKeyframe(to: iconRootLayer, keyPath: "transform.scale", values: [1, 1.12, 1], duration: dur)

        case .blink:
            addKeyframe(to: iconRootLayer, keyPath: "transform.scale.y", values: [1.0, 0.16, 1.1, 1.0], duration: dur * 1.1)

        case .wiggle:
            addKeyframe(
                to: accentLayer,
                keyPath: "transform.rotation.z",
                values: [0, -0.26, 0.18, -0.10, 0],
                duration: dur * 1.25
            )
            addKeyframe(to: accentLayer, keyPath: "transform.translation.x", values: [0, 1.0, -0.8, 0], duration: dur * 1.25)

        case .tilt:
            addKeyframe(to: accentLayer, keyPath: "transform.rotation.z", values: [0, -0.16, 0.12, 0], duration: dur * 1.1)
            addKeyframe(to: iconRootLayer, keyPath: "transform.scale", values: [1.0, 1.16, 1.0], duration: dur)

        case .pin:
            addKeyframe(to: accentLayer, keyPath: "transform.translation.y", values: [0, -2.6, 1.2, 0], duration: dur * 1.2)
            addKeyframe(to: accentLayer, keyPath: "transform.rotation.z", values: [0, -0.28, 0.06, 0], duration: dur * 1.2)

        case .trash:
            // Lid lifts and tilts open while bin shakes subtly.
            addKeyframe(to: accentLayer, keyPath: "transform.translation.y", values: [0, -2.4, -1.4, 0], duration: dur * 1.25)
            addKeyframe(to: accentLayer, keyPath: "transform.rotation.z", values: [0, -0.28, 0.12, 0], duration: dur * 1.25)
            addKeyframe(to: baseLayer, keyPath: "transform.translation.x", values: [0, -1.1, 1.1, -0.5, 0], duration: dur * 1.25)

        case .launch:
            addKeyframe(to: accentLayer, keyPath: "transform.translation.x", values: [0, 2.8, -0.4, 0], duration: dur * 1.15)
            addKeyframe(to: accentLayer, keyPath: "transform.translation.y", values: [0, -2.8, 0.4, 0], duration: dur * 1.15)

        case .drop:
            addKeyframe(to: accentLayer, keyPath: "transform.translation.y", values: [0, 2.6, -0.7, 0], duration: dur * 1.15)

        case .tiltLeft:
            addKeyframe(to: iconRootLayer, keyPath: "transform.rotation.z", values: [0, -0.45, 0.1, 0], duration: dur * 1.15)

        case .tiltRight:
            addKeyframe(to: iconRootLayer, keyPath: "transform.rotation.z", values: [0, 0.45, -0.1, 0], duration: dur * 1.15)

        case .spin:
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -Double.pi * 2
            spin.duration = DesignTokens.Motion.Duration.slow * 1.2
            spin.timingFunction = PinMotion.timingFunction((0.2, 0.9, 0.25, 1.0))
            iconRootLayer.add(spin, forKey: "pin.click.spin")

        case .flip:
            addKeyframe(to: iconRootLayer, keyPath: "transform.rotation.z", values: [0, Double.pi], duration: dur * 1.2)

        case .nudgeUp:
            addKeyframe(to: accentLayer, keyPath: "transform.translation.y", values: [0, -2.8, 0.5, 0], duration: dur)

        case .nudgeDown:
            addKeyframe(to: accentLayer, keyPath: "transform.translation.y", values: [0, 2.8, -0.5, 0], duration: dur)

        case .bounce:
            addKeyframe(to: iconRootLayer, keyPath: "transform.scale", values: [1.0, 1.18, 0.94, 1.0], duration: dur)
        }
    }

    private func addKeyframe(to target: CALayer, keyPath: String, values: [Any], duration: TimeInterval) {
        let anim = CAKeyframeAnimation(keyPath: keyPath)
        anim.values = values
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        anim.isRemovedOnCompletion = true
        target.add(anim, forKey: "pin.click.\(keyPath)")
    }
}

// MARK: - SwiftUI Vector Shape & Animated Action Icon Button (macOS 13+)

struct PinVectorShape: Shape {
    let paths: [String]
    let viewBox: CGFloat

    func path(in rect: CGRect) -> Path {
        let raw = PinSVGPathCache.path(for: paths)
        let scale = min(rect.width, rect.height) / max(1, viewBox)
        let dx = rect.minX + (rect.width - viewBox * scale) * 0.5
        let dy = rect.minY + (rect.height - viewBox * scale) * 0.5
        var t = CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
        return Path(raw.copy(using: &t) ?? raw)
    }
}

/// Renders a two-layer geometric vector icon from `PinVectorIcons` with optional active motion phase.
struct PinVectorIconView: View {
    let spec: PinVectorIconSpec
    var size: CGFloat = 14
    var color: Color = DesignTokens.Theme.Text.primary.color
    var pulsePhase: Bool = false

    private var strokeWidth: CGFloat {
        spec.strokeWidth * (size / max(1, spec.viewBox))
    }

    var body: some View {
        ZStack {
            if !spec.basePaths.isEmpty {
                PinVectorShape(paths: spec.basePaths, viewBox: spec.viewBox)
                    .stroke(color, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round))
                    .offset(baseOffset)
            }
            if !spec.accentPaths.isEmpty {
                Group {
                    if spec.filledAccent {
                        PinVectorShape(paths: spec.accentPaths, viewBox: spec.viewBox)
                            .fill(color)
                    } else {
                        PinVectorShape(paths: spec.accentPaths, viewBox: spec.viewBox)
                            .stroke(color, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round))
                    }
                }
                .offset(accentOffset)
                .rotationEffect(accentRotation)
                .scaleEffect(accentScale)
            }
        }
        .scaleEffect(x: rootScaleX, y: rootScaleY)
        .rotationEffect(rootRotation)
        .frame(width: size, height: size)
    }

    private var baseOffset: CGSize {
        guard pulsePhase else { return .zero }
        switch spec.motion {
        case .trash: return CGSize(width: -0.9, height: 0)
        default: return .zero
        }
    }

    private var accentOffset: CGSize {
        guard pulsePhase else { return .zero }
        switch spec.motion {
        case .copy: return CGSize(width: 1.6, height: -1.6)
        case .pin: return CGSize(width: 0, height: -2.2)
        case .trash: return CGSize(width: 0, height: -2.0)
        case .launch: return CGSize(width: 2.2, height: -2.2)
        case .drop: return CGSize(width: 0, height: 2.2)
        case .nudgeUp: return CGSize(width: 0, height: -2.4)
        case .nudgeDown: return CGSize(width: 0, height: 2.4)
        case .wiggle: return CGSize(width: 0.9, height: -0.5)
        default: return .zero
        }
    }

    private var accentRotation: Angle {
        guard pulsePhase else { return .zero }
        switch spec.motion {
        case .wiggle: return .degrees(-14)
        case .tilt: return .degrees(-10)
        case .pin: return .degrees(-14)
        case .trash: return .degrees(-16)
        default: return .zero
        }
    }

    private var accentScale: CGFloat {
        guard pulsePhase else { return 1.0 }
        switch spec.motion {
        case .copy, .tilt: return 1.08
        default: return 1.0
        }
    }

    private var rootScaleX: CGFloat {
        guard pulsePhase else { return 1.0 }
        switch spec.motion {
        case .bounce: return 1.15
        default: return 1.0
        }
    }

    private var rootScaleY: CGFloat {
        guard pulsePhase else { return 1.0 }
        switch spec.motion {
        case .blink: return 0.22
        case .bounce: return 1.15
        default: return 1.0
        }
    }

    private var rootRotation: Angle {
        guard pulsePhase else { return .zero }
        switch spec.motion {
        case .tiltLeft: return .degrees(-24)
        case .tiltRight: return .degrees(24)
        case .spin: return .degrees(-180)
        case .flip: return .degrees(180)
        default: return .zero
        }
    }
}

/// ⭐5 Vector Check Morph — morphs any `PinVectorIconSpec` into a vibrant green checkmark
/// with bouncy scale spring and automatic restoration via `PinCheckMorphState`.
struct PinCheckMorphVectorIcon: View {
    let spec: PinVectorIconSpec
    let isChecked: Bool
    var size: CGFloat = 13
    var normalColor: Color = DesignTokens.Theme.Text.primary.color
    var pulsePhase: Bool = false

    var body: some View {
        ZStack {
            PinVectorIconView(spec: spec, size: size, color: normalColor, pulsePhase: pulsePhase)
                .opacity(isChecked ? 0 : 1)
                .scaleEffect(isChecked ? 0.55 : 1.0)

            PinVectorIconView(
                spec: PinVectorIcons.check,
                size: size,
                color: DesignTokens.Theme.Status.success.color
            )
            .opacity(isChecked ? 1 : 0)
            .scaleEffect(isChecked ? 1.0 : 0.55)
        }
        .animation(PinMotion.resolved(DesignTokens.Motion.Spring.bouncy), value: isChecked)
    }
}

/// Interactive SwiftUI icon button with rounded hover pill, press bounce,
/// semantic multi-part click micro-animation, and optional Check Morph state.
struct PinActionIconButton: View {
    enum Tone {
        case neutral
        case accent
        case danger
        case darkGlass
    }

    let spec: PinVectorIconSpec
    var size: CGFloat = 13.5
    var hitSize: CGFloat = 26
    var cornerRadius: CGFloat = 6
    var tone: Tone = .neutral
    var active: Bool = false
    var isLoading: Bool = false
    var isChecked: Bool = false
    var help: String = ""
    let action: () -> Void

    @State private var hovered = false
    @State private var pulsing = false
    @State private var pulseResetWork: DispatchWorkItem?

    var body: some View {
        Button {
            triggerPulse()
            action()
        } label: {
            Group {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    PinCheckMorphVectorIcon(
                        spec: spec,
                        isChecked: isChecked,
                        size: size,
                        normalColor: foregroundColor,
                        pulsePhase: pulsing
                    )
                }
            }
            .frame(width: hitSize, height: hitSize)
            .background(
                backgroundFill,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(PinIconPressButtonStyle())
        .onHover { isOver in
            if PinMotion.allowsFade {
                withAnimation(PinMotion.instant) { hovered = isOver }
            } else {
                hovered = isOver
            }
        }
        .onDisappear {
            pulseResetWork?.cancel()
            pulseResetWork = nil
        }
        .help(help)
    }

    private var foregroundColor: Color {
        switch tone {
        case .neutral:
            if active { return DesignTokens.Theme.Accent.fg.color }
            return hovered
                ? DesignTokens.Theme.Text.primary.color
                : DesignTokens.Theme.Text.secondary.color
        case .accent:
            return DesignTokens.Theme.Accent.fg.color
        case .danger:
            return hovered
                ? DesignTokens.Theme.Status.danger.color
                : DesignTokens.Theme.Text.secondary.color
        case .darkGlass:
            if active { return DesignTokens.Aurora.end.color }
            return hovered ? .white : Color.white.opacity(0.88)
        }
    }

    private var backgroundFill: Color {
        switch tone {
        case .neutral:
            if active { return DesignTokens.Theme.Accent.soft.color }
            return hovered ? DesignTokens.Theme.Card.hover.color : .clear
        case .accent:
            return hovered ? DesignTokens.Theme.Accent.soft.color : .clear
        case .danger:
            return hovered ? DesignTokens.Theme.Status.dangerSoft.color : .clear
        case .darkGlass:
            if active { return Color.white.opacity(0.22) }
            return hovered ? Color.white.opacity(0.16) : .clear
        }
    }

    private func triggerPulse() {
        PinMotion.haptic(.generic)
        guard PinMotion.allowsTransform else { return }
        pulseResetWork?.cancel()
        withAnimation(PinMotion.resolved(DesignTokens.Motion.Spring.snappy)) {
            pulsing = true
        }
        let work = DispatchWorkItem {
            withAnimation(PinMotion.resolved(DesignTokens.Motion.Spring.bouncy)) {
                pulsing = false
            }
        }
        pulseResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.17, execute: work)
    }
}

private struct PinIconPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && PinMotion.allowsTransform ? 0.86 : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(
                configuration.isPressed
                    ? PinMotion.instant
                    : PinMotion.resolved(DesignTokens.Motion.Spring.bouncy),
                value: configuration.isPressed
            )
    }
}
