import AppKit
import SwiftUI

struct PinImageView: View {
    @ObservedObject var vm: PinViewModel
    @ObservedObject var locale: ThemeLocaleService
    @State private var isHovering: Bool = false

    var body: some View {
        GeometryReader { geo in
            let imageRect = CGRect(origin: .zero, size: geo.size)

            ZStack {
                Image(nsImage: vm.image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()

                if vm.isOcrActive {
                    OcrTextOverlayView(
                        blocks: vm.ocrBlocks,
                        imageRect: imageRect,
                        showSelectionHighlight: true
                    )
                }

                // Hover Floating Toolbar (Top-right)
                if isHovering || vm.isOcrLoading {
                    VStack {
                        HStack {
                            Spacer()
                            hoverToolbar
                        }
                        Spacer()
                    }
                    .padding(8)
                    .transition(.opacity)
                }

                // Ephemeral Zoom / Status Toast (Bottom-center)
                if let toast = vm.toastText {
                    VStack {
                        Spacer()
                        Text(toast)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.72), in: Capsule())
                            .padding(.bottom, 10)
                    }
                    .allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.white.opacity(0.32), lineWidth: 1)
            )
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                if !vm.isOcrActive {
                    vm.close()
                }
            }
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.14)) {
                    isHovering = hovering
                }
            }
        }
    }

    private var hoverToolbar: some View {
        HStack(spacing: 4) {
            PinToolbarIconButton(
                icon: vm.isSemiTransparent ? "circle.lefthalf.filled" : "circle.fill",
                active: vm.isSemiTransparent,
                help: locale.t("半透明切换 (62%)", "Toggle Opacity (62%)")
            ) { vm.toggleOpacity() }

            PinToolbarIconButton(
                icon: "text.viewfinder",
                active: vm.isOcrActive,
                isLoading: vm.isOcrLoading,
                help: locale.t("OCR 选字 (O)", "Live-Text OCR (O)")
            ) { vm.toggleOcr() }

            PinToolbarIconButton(
                icon: "character.book.closed",
                active: false,
                help: locale.t("翻译此图", "Translate Image")
            ) { vm.sendToTranslate() }

            PinToolbarIconButton(
                icon: "doc.on.doc",
                active: false,
                help: locale.t("复制图片 (⌘C)", "Copy Image (⌘C)")
            ) { vm.copyImage() }

            PinToolbarIconButton(
                icon: "square.and.arrow.down",
                active: false,
                help: locale.t("保存桌面 (⌘S)", "Save to Desktop (⌘S)")
            ) { vm.saveToDesktop() }

            Divider()
                .frame(height: 12)
                .background(Color.white.opacity(0.25))

            PinToolbarIconButton(
                icon: "xmark",
                active: false,
                help: locale.t("关闭 (双击 / Esc)", "Close (Double-click / Esc)")
            ) { vm.close() }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.72), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.75))
    }
}

private struct PinToolbarIconButton: View {
    let icon: String
    let active: Bool
    var isLoading: Bool = false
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
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(active ? .accentColor : .white.opacity(0.92))
                }
            }
            .frame(width: 22, height: 22)
            .background(active ? Color.white.opacity(0.18) : Color.clear, in: Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
