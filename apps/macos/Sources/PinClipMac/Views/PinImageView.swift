import AppKit
import SwiftUI

struct PinImageView: View {
    static let glowPadding: CGFloat = 18

    @ObservedObject var vm: PinViewModel
    @ObservedObject var locale: ThemeLocaleService
    @StateObject private var copyMorph = PinCheckMorphState()

    @State private var isHovering: Bool = false
    @State private var showToolbar: Bool = false
    @State private var toolbarHideWorkItem: DispatchWorkItem?

    // ⭐1 Pin Drop landing bounce & corner pin badge pop
    @State private var dropScale: CGFloat = 1.0
    @State private var showPinDropBadge: Bool = false
    @State private var pinBadgeWorkItem: DispatchWorkItem?

    private var showAuroraGlow: Bool {
        locale.pinFocusGlow && (vm.isFocused || isHovering || vm.isDragging)
    }

    var body: some View {
        GeometryReader { geo in
            let innerW = max(1, geo.size.width - Self.glowPadding * 2)
            let innerH = max(1, geo.size.height - Self.glowPadding * 2)
            let imageRect = CGRect(x: 0, y: 0, width: innerW, height: innerH)
            let compactToolbar = innerW < 215
            let cornerRadius = DesignTokens.Radius.pinWindow
            let shadowSpec = vm.isDragging ? DesignTokens.Shadow.dragging : DesignTokens.Shadow.lifted

            Image(nsImage: vm.image)
                .resizable()
                .interpolation(.high)
                .frame(width: innerW, height: innerH)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                // Native AppKit drag surface sits directly over the image (and BELOW toolbar buttons),
                // giving 120fps WindowServer dragging, 14pt screen-edge magnetic snap, & double-click close.
                .overlay {
                    if !vm.isOcrActive {
                        PinWindowDragSurface(
                            glowPadding: Self.glowPadding,
                            onDoubleClick: { vm.close() },
                            onDragChanged: { dragging in
                                if PinMotion.allowsTransform {
                                    withAnimation(PinMotion.resolved(DesignTokens.Motion.Spring.bouncy)) {
                                        vm.isDragging = dragging
                                    }
                                } else {
                                    vm.isDragging = dragging
                                }
                            }
                        )
                    } else {
                        OcrTextOverlayView(
                            blocks: vm.ocrBlocks,
                            imageRect: imageRect,
                            showSelectionHighlight: true,
                            isChinese: locale.isChinese
                        )
                    }
                }
                // ⭐3 Aurora Scan Beam during OCR
                .overlay {
                    if vm.isOcrLoading {
                        PinScanBeamView(isActive: vm.isOcrLoading)
                            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                            .allowsHitTesting(false)
                    }
                }
                // Crisp border: dashed accent border in click-through mode, aurora gradient when focused/hovered
                .overlay {
                    if vm.isClickThrough {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(
                                DesignTokens.Aurora.swiftUIDiagonalGradient,
                                style: StrokeStyle(lineWidth: 1.5, dash: [5, 3])
                            )
                            .allowsHitTesting(false)
                    } else {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(
                                showAuroraGlow
                                    ? AnyShapeStyle(DesignTokens.Aurora.swiftUIDiagonalGradient)
                                    : AnyShapeStyle(DesignTokens.Theme.Border.strong.color),
                                lineWidth: showAuroraGlow ? 1.5 : 1.0
                            )
                            .allowsHitTesting(false)
                    }
                }
                // ⭐1 Corner Pin Drop confirmation badge
                .overlay(alignment: .topLeading) {
                    if showPinDropBadge {
                        ZStack {
                            Circle()
                                .fill(DesignTokens.Aurora.swiftUIDiagonalGradient)
                                .frame(width: 24, height: 24)
                                .shadow(color: DesignTokens.Aurora.glow.color.opacity(0.45), radius: 6, y: 2)
                            Image(systemName: PinClipIcons.pinFilled)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.white)
                        }
                        .padding(8)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                        .allowsHitTesting(false)
                    }
                }
                // Floating L2 hover toolbar (hidden while click-through control pill is shown)
                .overlay(alignment: .topTrailing) {
                    if !vm.isClickThrough && (showToolbar || vm.isOcrLoading) {
                        hoverToolbar(compact: compactToolbar)
                            .padding(7)
                            .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .topTrailing)))
                    }
                }
                // Floating PinHUD feedback
                .overlay(alignment: .bottom) {
                    if let toast = vm.toastText {
                        PinHUDView(text: toast, icon: vm.toastIcon, isError: vm.toastIsError)
                            .padding(.bottom, 10)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .scaleEffect(vm.isDragging ? 1.01 : dropScale)
                // Elevation shadow + optional Aurora outer glow
                .shadow(
                    color: showAuroraGlow
                        ? DesignTokens.Aurora.glow.color.opacity(isHovering || vm.isDragging ? 0.52 : 0.34)
                        : Color.black.opacity(shadowSpec.opacity),
                    radius: showAuroraGlow ? (isHovering || vm.isDragging ? 13 : 9) : shadowSpec.blur / 2.2,
                    x: 0,
                    y: showAuroraGlow ? 2 : shadowSpec.y / 2
                )
                .padding(Self.glowPadding)
                .animation(PinMotion.resolvedFade, value: showAuroraGlow)
                .animation(PinMotion.resolved(DesignTokens.Motion.Spring.bouncy), value: vm.toastText)
                .onHover { hovering in
                    handleHoverChange(hovering)
                }
                .onAppear {
                    playPinDropLanding()
                }
                .onDisappear {
                    toolbarHideWorkItem?.cancel()
                    pinBadgeWorkItem?.cancel()
                    copyMorph.reset()
                }
                .onChange(of: vm.copySuccessCounter) { _ in
                    copyMorph.trigger()
                }
        }
    }

    private func playPinDropLanding() {
        PinMotion.haptic(.alignment)
        guard PinMotion.allowsTransform else { return }

        dropScale = 1.045
        showPinDropBadge = false
        DispatchQueue.main.async {
            withAnimation(PinMotion.animation(DesignTokens.Motion.Spring.bouncy)) {
                dropScale = 1.0
                showPinDropBadge = true
            }
        }

        pinBadgeWorkItem?.cancel()
        let work = DispatchWorkItem {
            withAnimation(PinMotion.resolvedFade) {
                showPinDropBadge = false
            }
        }
        pinBadgeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: work)
    }

    private func handleHoverChange(_ hovering: Bool) {
        isHovering = hovering
        toolbarHideWorkItem?.cancel()
        toolbarHideWorkItem = nil

        if hovering {
            if PinMotion.isOff {
                showToolbar = true
            } else {
                withAnimation(PinMotion.fast) {
                    showToolbar = true
                }
            }
        } else {
            let work = DispatchWorkItem {
                if PinMotion.isOff {
                    showToolbar = false
                } else {
                    withAnimation(PinMotion.fast) {
                        showToolbar = false
                    }
                }
            }
            toolbarHideWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
    }

    private func hoverToolbar(compact: Bool) -> some View {
        let iconSz: CGFloat = compact ? 11.5 : 13
        let hitSz: CGFloat = compact ? 20 : 24
        return HStack(spacing: compact ? 2 : 3) {
            PinActionIconButton(
                spec: PinVectorIcons.opacity,
                size: iconSz,
                hitSize: hitSz,
                cornerRadius: hitSz * 0.5,
                tone: .darkGlass,
                active: vm.isSemiTransparent,
                help: locale.str(L10n.Pin.toggleOpacity)
            ) { vm.toggleOpacity() }

            PinActionIconButton(
                spec: PinVectorIcons.clickThrough,
                size: iconSz,
                hitSize: hitSz,
                cornerRadius: hitSz * 0.5,
                tone: .darkGlass,
                active: vm.isClickThrough,
                help: locale.str(L10n.Pin.clickThrough)
            ) { vm.toggleClickThrough() }

            PinActionIconButton(
                spec: PinVectorIcons.ocr,
                size: iconSz,
                hitSize: hitSz,
                cornerRadius: hitSz * 0.5,
                tone: .darkGlass,
                active: vm.isOcrActive,
                isLoading: vm.isOcrLoading,
                help: locale.str(L10n.Pin.toggleOcr)
            ) { vm.toggleOcr() }

            if !compact {
                PinActionIconButton(
                    spec: PinVectorIcons.translate,
                    size: iconSz,
                    hitSize: hitSz,
                    cornerRadius: hitSz * 0.5,
                    tone: .darkGlass,
                    help: locale.str(L10n.Pin.translate)
                ) { vm.sendToTranslate() }
            }

            // ⭐5 Copy button with Vector Check Morph
            PinActionIconButton(
                spec: PinVectorIcons.copy,
                size: iconSz,
                hitSize: hitSz,
                cornerRadius: hitSz * 0.5,
                tone: .darkGlass,
                isChecked: copyMorph.isChecked,
                help: locale.str(L10n.Pin.copy)
            ) { vm.copyImage() }

            if !compact {
                PinActionIconButton(
                    spec: PinVectorIcons.save,
                    size: iconSz,
                    hitSize: hitSz,
                    cornerRadius: hitSz * 0.5,
                    tone: .darkGlass,
                    help: locale.str(L10n.Pin.save)
                ) { vm.saveToDesktop() }
            }

            Divider()
                .frame(height: 11)
                .background(Color.white.opacity(0.25))

            PinActionIconButton(
                spec: PinVectorIcons.close,
                size: compact ? 10.5 : 11.5,
                hitSize: hitSz,
                cornerRadius: hitSz * 0.5,
                tone: .darkGlass,
                help: locale.str(L10n.Pin.close)
            ) { vm.close() }
        }
        .padding(.horizontal, compact ? 5 : 7)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.78), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.75))
        .fixedSize()
    }
}

/// Native AppKit view that delegates left-mouse drags directly to `NSWindow.performDrag(with:)`
/// so borderless floating panels drag at 120fps anywhere on the image, with 14pt screen-edge magnetic snap.
private struct PinWindowDragSurface: NSViewRepresentable {
    let glowPadding: CGFloat
    let onDoubleClick: () -> Void
    let onDragChanged: (Bool) -> Void

    func makeNSView(context: Context) -> PinDragNSView {
        let view = PinDragNSView()
        view.glowPadding = glowPadding
        view.onDoubleClick = onDoubleClick
        view.onDragChanged = onDragChanged
        return view
    }

    func updateNSView(_ nsView: PinDragNSView, context: Context) {
        nsView.glowPadding = glowPadding
        nsView.onDoubleClick = onDoubleClick
        nsView.onDragChanged = onDragChanged
    }
}

private final class PinDragNSView: NSView {
    private static let snapThreshold: CGFloat = 14

    var glowPadding: CGFloat = 18
    var onDoubleClick: (() -> Void)?
    var onDragChanged: ((Bool) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        guard let window else { return }
        let startOrigin = window.frame.origin
        onDragChanged?(true)
        window.performDrag(with: event)
        let moved = hypot(window.frame.origin.x - startOrigin.x, window.frame.origin.y - startOrigin.y)
        if moved >= 1.0 {
            snapToScreenEdgesIfNeeded(window: window)
        }
        onDragChanged?(false)
    }

    private func snapToScreenEdgesIfNeeded(window: NSWindow) {
        let screen = window.screen
            ?? NSScreen.screens.first(where: { $0.frame.intersects(window.frame) })
            ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }

        var origin = window.frame.origin
        let contentMinX = origin.x + glowPadding
        let contentMaxX = origin.x + window.frame.width - glowPadding
        let contentMinY = origin.y + glowPadding
        let contentMaxY = origin.y + window.frame.height - glowPadding

        var didSnap = false
        if abs(contentMinX - visible.minX) <= Self.snapThreshold {
            origin.x = visible.minX - glowPadding
            didSnap = true
        } else if abs(contentMaxX - visible.maxX) <= Self.snapThreshold {
            origin.x = visible.maxX - window.frame.width + glowPadding
            didSnap = true
        }

        if abs(contentMinY - visible.minY) <= Self.snapThreshold {
            origin.y = visible.minY - glowPadding
            didSnap = true
        } else if abs(contentMaxY - visible.maxY) <= Self.snapThreshold {
            origin.y = visible.maxY - window.frame.height + glowPadding
            didSnap = true
        }

        if didSnap {
            PinMotion.haptic(.alignment)
            let snapped = NSRect(origin: NSPoint(x: round(origin.x), y: round(origin.y)), size: window.frame.size)
            window.setFrame(snapped, display: true, animate: PinMotion.allowsTransform)
        }
    }
}
