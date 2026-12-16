import AppKit
import SwiftUI

struct PinImageView: View {
    static let glowPadding: CGFloat = 16

    @ObservedObject var vm: PinViewModel
    @ObservedObject var locale: ThemeLocaleService
    @State private var isHovering: Bool = false

    var body: some View {
        GeometryReader { geo in
            let innerW = max(1, geo.size.width - Self.glowPadding * 2)
            let innerH = max(1, geo.size.height - Self.glowPadding * 2)
            let imageRect = CGRect(x: 0, y: 0, width: innerW, height: innerH)
            let compactToolbar = innerW < 215

            Image(nsImage: vm.image)
                .resizable()
                .interpolation(.high)
                .frame(width: innerW, height: innerH)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                // Native AppKit drag surface sits directly over the image (and BELOW toolbar buttons),
                // giving 120fps WindowServer dragging & double-click close without breaking buttons or OCR.
                .overlay {
                    if !vm.isOcrActive {
                        PinWindowDragSurface(onDoubleClick: { vm.close() })
                    } else {
                        OcrTextOverlayView(
                            blocks: vm.ocrBlocks,
                            imageRect: imageRect,
                            showSelectionHighlight: true
                        )
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if isHovering || vm.isOcrLoading {
                        hoverToolbar(compact: compactToolbar)
                            .padding(6)
                            .transition(.opacity)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let toast = vm.toastText {
                        Text(toast)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.76), in: Capsule())
                            .padding(.bottom, 8)
                            .allowsHitTesting(false)
                    }
                }
                // PixPin-style diffused luminous blue halo (no hard solid border line)
                .shadow(
                    color: DesignTokens.brandGradientStart.opacity(isHovering ? 0.58 : 0.36),
                    radius: isHovering ? 4 : 2.5,
                    x: 0,
                    y: 0
                )
                .shadow(
                    color: DesignTokens.brandGradientStart.opacity(isHovering ? 0.55 : 0.38),
                    radius: isHovering ? 12 : 9,
                    x: 0,
                    y: 0
                )
                .padding(Self.glowPadding)
                .onHover { hovering in
                    isHovering = hovering
                }
        }
    }

    private func hoverToolbar(compact: Bool) -> some View {
        HStack(spacing: compact ? 2 : 4) {
            PinToolbarIconButton(
                icon: vm.isSemiTransparent ? "circle.lefthalf.filled" : "circle.fill",
                active: vm.isSemiTransparent,
                compact: compact,
                help: locale.str(L10n.Pin.toggleOpacity)
            ) { vm.toggleOpacity() }

            PinToolbarIconButton(
                icon: PinClipIcons.ocrTranslate,
                active: vm.isOcrActive,
                isLoading: vm.isOcrLoading,
                compact: compact,
                help: locale.str(L10n.Pin.toggleOcr)
            ) { vm.toggleOcr() }

            if !compact {
                PinToolbarIconButton(
                    icon: PinClipIcons.translate,
                    active: false,
                    compact: compact,
                    help: locale.str(L10n.Pin.translate)
                ) { vm.sendToTranslate() }
            }

            PinToolbarIconButton(
                icon: PinClipIcons.copy,
                active: false,
                compact: compact,
                help: locale.str(L10n.Pin.copy)
            ) { vm.copyImage() }

            if !compact {
                PinToolbarIconButton(
                    icon: PinClipIcons.save,
                    active: false,
                    compact: compact,
                    help: locale.str(L10n.Pin.save)
                ) { vm.saveToDesktop() }
            }

            Divider()
                .frame(height: 11)
                .background(Color.white.opacity(0.25))

            PinToolbarIconButton(
                icon: "xmark",
                active: false,
                compact: compact,
                help: locale.str(L10n.Pin.close)
            ) { vm.close() }
        }
        .padding(.horizontal, compact ? 5 : 6)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.76), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.20), lineWidth: 0.75))
        .fixedSize()
    }
}

/// Native AppKit view that delegates left-mouse drags directly to `NSWindow.performDrag(with:)`
/// so borderless floating panels drag at 120fps anywhere on the image.
private struct PinWindowDragSurface: NSViewRepresentable {
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> PinDragNSView {
        let view = PinDragNSView()
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ nsView: PinDragNSView, context: Context) {
        nsView.onDoubleClick = onDoubleClick
    }
}

private final class PinDragNSView: NSView {
    var onDoubleClick: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        window?.performDrag(with: event)
    }
}

private struct PinToolbarIconButton: View {
    let icon: String
    let active: Bool
    var isLoading: Bool = false
    var compact: Bool = false
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .colorScheme(.dark)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: compact ? 10.5 : 11.5, weight: .semibold))
                        .foregroundColor(active ? .accentColor : .white.opacity(0.92))
                }
            }
            .frame(width: compact ? 19 : 22, height: compact ? 19 : 22)
            .background(active ? Color.white.opacity(0.18) : Color.clear, in: Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
