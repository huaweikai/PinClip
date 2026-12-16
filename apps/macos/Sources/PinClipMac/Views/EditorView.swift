import AppKit
import SwiftUI

struct EditorView: View {
    @ObservedObject var vm: EditorViewModel
    @ObservedObject var locale: ThemeLocaleService

    private let stageTopPad: CGFloat = 14
    private let stageSidePad: CGFloat = 18
    private let stageBottomPad: CGFloat = 56

    var body: some View {
        VStack(spacing: 0) {
            topToolbar
            Divider()
            canvasStage
            Divider()
            bottomActionBar
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 660, minHeight: 440)
    }

    // MARK: - Dedicated Full-Width Toolbar Row (below native titlebar)

    private var topToolbar: some View {
        HStack(spacing: 8) {
            // Balance right history group so tool capsule stays centered without ZStack overlap
            Color.clear
                .frame(width: 90, height: 1)

            Spacer(minLength: 8)

            // Centered Floating Tool Capsule
            HStack(spacing: 3) {
                toolIconButton(.rect, icon: "rectangle", shortcut: "1", help: locale.t("矩形 (1)", "Rectangle (1)"))
                toolIconButton(.arrow, icon: "arrow.up.right", shortcut: "2", help: locale.t("箭头 (2)", "Arrow (2)"))
                toolIconButton(.pen, icon: "scribble.variable", shortcut: "3", help: locale.t("画笔 (3)", "Freehand Pen (3)"))
                toolIconButton(.mosaic, icon: "checkerboard.rectangle", shortcut: "4", help: locale.t("马赛克 (4)", "Mosaic Blur (4)"))
                toolIconButton(.text, icon: "t.square", shortcut: "5", help: locale.t("文字标注 (5)", "Text Annotation (5)"))

                Divider()
                    .frame(height: 16)
                    .padding(.horizontal, 3)

                Button {
                    vm.toggleOcr()
                } label: {
                    HStack(spacing: 4) {
                        if vm.isOcrLoading {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "text.viewfinder")
                                .font(.system(size: 13, weight: .medium))
                        }
                        Text("OCR")
                            .font(.system(size: 11.5, weight: .semibold))
                            .fixedSize()
                    }
                    .foregroundColor(vm.isOcrActive ? .white : .primary.opacity(0.85))
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(
                        vm.isOcrActive ? Color.accentColor : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("o", modifiers: [])
                .help(locale.t("本地 OCR 选字模式 (O)", "Live-Text OCR Selection (O)"))
            }
            .padding(3)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.75)
            )
            .fixedSize()

            Spacer(minLength: 8)

            // Right-aligned Compact History Controls
            HStack(spacing: 2) {
                ToolbarIconButton(
                    icon: "arrow.uturn.backward",
                    help: locale.t("撤销 (⌘Z)", "Undo (⌘Z)"),
                    disabled: !vm.canUndo
                ) { vm.undo() }
                .keyboardShortcut("z", modifiers: .command)

                ToolbarIconButton(
                    icon: "arrow.uturn.forward",
                    help: locale.t("重做 (⇧⌘Z)", "Redo (⇧⌘Z)"),
                    disabled: !vm.canRedo
                ) { vm.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift])

                ToolbarIconButton(
                    icon: "arrow.counterclockwise",
                    help: locale.t("重置全部标注", "Reset All Annotations"),
                    disabled: !vm.canUndo
                ) { vm.resetAnnotations() }
            }
            .padding(3)
            .frame(width: 90)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(VisualEffectView(material: .headerView, blendingMode: .withinWindow))
    }

    private func toolIconButton(
        _ tool: AnnotationTool,
        icon: String,
        shortcut: KeyEquivalent,
        help: String
    ) -> some View {
        let isSelected = vm.activeTool == tool && !vm.isOcrActive
        return Button {
            if vm.isOcrActive { vm.toggleOcr() }
            vm.activeTool = tool
        } label: {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                .foregroundColor(isSelected ? .accentColor : .primary.opacity(0.82))
                .frame(width: 30, height: 26)
                .background(
                    isSelected ? Color(nsColor: .controlBackgroundColor) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                )
                .shadow(color: isSelected ? Color.black.opacity(0.12) : .clear, radius: 1.5, y: 0.5)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcut, modifiers: [])
        .help(help)
    }

    // MARK: - Center Canvas Stage + Floating Frosted Style Pill

    private var canvasStage: some View {
        GeometryReader { geo in
            let availW = max(1, geo.size.width - stageSidePad * 2)
            let availH = max(1, geo.size.height - stageTopPad - stageBottomPad)
            let fitRect = ImageGeometry.aspectFitRect(
                imageSize: NSSize(width: vm.imageWidth, height: vm.imageHeight),
                in: CGSize(width: availW, height: availH)
            )
            let shiftedRect = CGRect(
                x: fitRect.minX + stageSidePad,
                y: fitRect.minY + stageTopPad,
                width: fitRect.width,
                height: fitRect.height
            )

            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.13)

                AnnotationCanvasView(vm: vm)
                    .padding(EdgeInsets(top: stageTopPad, leading: stageSidePad, bottom: stageBottomPad, trailing: stageSidePad))

                if vm.isOcrActive {
                    OcrTextOverlayView(
                        blocks: vm.ocrBlocks,
                        imageRect: shiftedRect,
                        showSelectionHighlight: true
                    )
                }

                // Floating Frosted Color & Stroke Pill (Bottom-Center)
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        if !vm.isOcrActive {
                            floatingStylePill
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                        Spacer()
                    }
                    .padding(.bottom, 12)
                }
            }
        }
    }

    private var floatingStylePill: some View {
        HStack(spacing: 10) {
            // Color Palette Dots
            if vm.activeTool != .mosaic {
                HStack(spacing: 7) {
                    ForEach(0..<EditorViewModel.palette.count, id: \.self) { idx in
                        let nsColor = EditorViewModel.palette[idx]
                        let isSelected = vm.activeColorIndex == idx
                        Button {
                            vm.activeColorIndex = idx
                        } label: {
                            Circle()
                                .fill(Color(nsColor: nsColor))
                                .frame(width: 15, height: 15)
                                .overlay(
                                    Circle()
                                        .stroke(Color.primary.opacity(0.25), lineWidth: 0.75)
                                )
                                .padding(2.5)
                                .overlay(
                                    Circle()
                                        .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 1.8)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Divider().frame(height: 16)
            }

            // Visual Stroke-Size Dots (Small / Medium / Large)
            HStack(spacing: 4) {
                let dotSizes: [CGFloat] = [5, 8.5, 12]
                ForEach(0..<EditorViewModel.strokePresets.count, id: \.self) { idx in
                    let isSelected = vm.strokePresetIndex == idx
                    Button {
                        vm.strokePresetIndex = idx
                    } label: {
                        Circle()
                            .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.55))
                            .frame(width: dotSizes[idx], height: dotSizes[idx])
                            .frame(width: 24, height: 24)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.16) : Color.clear,
                                in: Circle()
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(EditorViewModel.strokePresets[idx].label)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule()
                .stroke(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.14), radius: 8, y: 3)
    }

    // MARK: - Bottom Action Bar

    private var bottomActionBar: some View {
        HStack(spacing: 8) {
            Text(vm.statusText)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 12)

            Button {
                vm.sendToTranslate()
            } label: {
                Label(locale.t("翻译", "Translate"), systemImage: "character.book.closed")
                    .fixedSize()
            }
            .controlSize(.regular)

            Button {
                vm.sendToPin()
            } label: {
                Label(locale.t("贴图", "Pin"), systemImage: "pin")
                    .fixedSize()
            }
            .controlSize(.regular)
            .keyboardShortcut("p", modifiers: [])
            .help(locale.t("置顶贴图 (P)", "Pin to Screen (P)"))

            Button {
                vm.saveToDesktop()
            } label: {
                Label(locale.t("保存", "Save"), systemImage: "square.and.arrow.down")
                    .fixedSize()
            }
            .controlSize(.regular)
            .keyboardShortcut("s", modifiers: .command)
            .help(locale.t("保存 PNG 到桌面 (⌘S)", "Save PNG to Desktop (⌘S)"))

            Button {
                vm.copyAndClose()
            } label: {
                Label(locale.t("复制完成", "Copy & Done"), systemImage: "doc.on.doc")
                    .fixedSize()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .keyboardShortcut(.return, modifiers: [])
            .help(locale.t("复制到剪贴板并关闭 (↵)", "Copy to Clipboard & Close (↵)"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(VisualEffectView(material: .headerView, blendingMode: .withinWindow))
    }
}

private struct ToolbarIconButton: View {
    let icon: String
    let help: String
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(disabled ? .secondary.opacity(0.45) : .primary.opacity(0.85))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }
}
