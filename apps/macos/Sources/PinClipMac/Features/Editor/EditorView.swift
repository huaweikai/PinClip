import AppKit
import SwiftUI

struct EditorView: View {
    @ObservedObject var vm: EditorViewModel
    @ObservedObject var locale: ThemeLocaleService
    @StateObject private var copyMorph = PinCheckMorphState()

    @State private var undoShake: CGFloat = 0
    @State private var redoShake: CGFloat = 0

    private let stageTopPad: CGFloat = 14
    private let stageSidePad: CGFloat = 18
    private let stageBottomPad: CGFloat = 68

    private var toolOptions: [PinSegmentedOption<AnnotationTool>] {
        [
            PinSegmentedOption(value: .rect, icon: PinClipIcons.toolRect, help: locale.str(L10n.Editor.toolRect)),
            PinSegmentedOption(value: .arrow, icon: PinClipIcons.toolArrow, help: locale.str(L10n.Editor.toolArrow)),
            PinSegmentedOption(value: .pen, icon: PinClipIcons.toolPen, help: locale.str(L10n.Editor.toolPen)),
            PinSegmentedOption(value: .mosaic, icon: PinClipIcons.toolMosaic, help: locale.str(L10n.Editor.toolMosaic)),
            PinSegmentedOption(value: .text, icon: PinClipIcons.toolText, help: locale.str(L10n.Editor.toolText)),
            PinSegmentedOption(value: .step, icon: PinClipIcons.toolStep, help: locale.str(L10n.Editor.toolStep)),
            PinSegmentedOption(value: .spotlight, icon: PinClipIcons.toolSpotlight, help: locale.str(L10n.Editor.toolSpotlight)),
            PinSegmentedOption(value: .ellipse, icon: PinClipIcons.toolEllipse, help: locale.str(L10n.Editor.toolEllipse)),
            PinSegmentedOption(value: .line, icon: PinClipIcons.toolLine, help: locale.str(L10n.Editor.toolLine)),
            PinSegmentedOption(value: .highlighter, icon: PinClipIcons.toolHighlighter, help: locale.str(L10n.Editor.toolHighlighter))
        ]
    }

    private var strokeOptions: [PinSegmentedOption<Int>] {
        EditorViewModel.strokePresets.enumerated().map { idx, preset in
            PinSegmentedOption(value: idx, title: preset.label, help: preset.label)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            canvasStage
            Divider()
            bottomActionBar
        }
        .background(DesignTokens.Theme.Surface.solid.color)
        .frame(minWidth: 920, idealWidth: 1020, minHeight: 500, idealHeight: 640)
        .onChange(of: vm.copySuccessCounter) { _ in
            copyMorph.trigger()
            vm.showHud(locale.str(L10n.Pin.toastCopied))
        }
        .onDisappear {
            copyMorph.reset()
        }
    }

    // MARK: - Center Canvas Stage + Bottom-Centered Floating L2 Capsule Toolbar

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
                DesignTokens.Theme.Surface.base.color

                // AppKit NSView canvas stays completely free of SwiftUI animations (AGENTS.md 120fps rule)
                AnnotationCanvasView(vm: vm, textPlaceholder: locale.str(L10n.Capture.textPlaceholder))
                    .padding(EdgeInsets(top: stageTopPad, leading: stageSidePad, bottom: stageBottomPad, trailing: stageSidePad))

                if vm.isOcrLoading || vm.isPrivacyScanning {
                    PinScanBeamView(isActive: vm.isOcrLoading || vm.isPrivacyScanning)
                        .frame(width: shiftedRect.width, height: shiftedRect.height)
                        .position(x: shiftedRect.midX, y: shiftedRect.midY)
                        .allowsHitTesting(false)
                }

                if vm.isOcrActive {
                    OcrTextOverlayView(
                        blocks: vm.ocrBlocks,
                        imageRect: shiftedRect,
                        isChinese: locale.isChinese
                    )
                }

                // Bottom-centered L2 floating capsule (PinFloatingToolbar)
                VStack(spacing: DesignTokens.Space.s2) {
                    Spacer()
                    if let hud = vm.hudText {
                        PinHUDView(
                            text: hud,
                            icon: vm.hudIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                            isError: vm.hudIsError
                        )
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    HStack {
                        Spacer()
                        floatingToolbarCapsule
                        Spacer()
                    }
                    .padding(.bottom, DesignTokens.Space.s3)
                }
                .animation(PinMotion.resolved(DesignTokens.Motion.Spring.bouncy), value: vm.hudText)
            }
        }
    }

    private var floatingToolbarCapsule: some View {
        HStack(spacing: DesignTokens.Space.s2) {
            // ⭐2 Segmented tool picker
            PinSegmentedControl(
                options: toolOptions,
                selection: Binding(
                    get: { vm.activeTool },
                    set: { next in
                        if vm.isOcrActive { vm.toggleOcr() }
                        vm.activeTool = next
                    }
                ),
                compact: true
            )

            // Hidden keyboard shortcuts 1-5 for tools
            Group {
                Button("") { selectTool(.rect) }.keyboardShortcut("1", modifiers: [])
                Button("") { selectTool(.arrow) }.keyboardShortcut("2", modifiers: [])
                Button("") { selectTool(.pen) }.keyboardShortcut("3", modifiers: [])
                Button("") { selectTool(.mosaic) }.keyboardShortcut("4", modifiers: [])
                Button("") { selectTool(.text) }.keyboardShortcut("5", modifiers: [])
                Button("") { selectTool(.step) }.keyboardShortcut("6", modifiers: [])
                Button("") { selectTool(.spotlight) }.keyboardShortcut("7", modifiers: [])
                Button("") { selectTool(.ellipse) }.keyboardShortcut("8", modifiers: [])
                Button("") { selectTool(.line) }.keyboardShortcut("9", modifiers: [])
                Button("") { selectTool(.highlighter) }.keyboardShortcut("0", modifiers: [])
            }
            .frame(width: 0, height: 0)
            .opacity(0)
            .allowsHitTesting(false)

            if !vm.isOcrActive {
                Divider().frame(height: 18)

                // Color swatches (scale 1.15 + white ring + snappy)
                if vm.activeTool != .mosaic {
                    HStack(spacing: 6) {
                        ForEach(0..<EditorViewModel.palette.count, id: \.self) { idx in
                            let nsColor = EditorViewModel.palette[idx]
                            let isSelected = vm.activeColorIndex == idx
                            Button {
                                if PinMotion.isOff {
                                    vm.activeColorIndex = idx
                                } else {
                                    withAnimation(PinMotion.resolved(DesignTokens.Motion.Spring.bouncy)) {
                                        vm.activeColorIndex = idx
                                    }
                                }
                            } label: {
                                Circle()
                                    .fill(Color(nsColor: nsColor))
                                    .frame(width: 15, height: 15)
                                    .overlay(
                                        Circle()
                                            .stroke(
                                                isSelected ? Color.white : DesignTokens.Theme.Border.strong.color,
                                                lineWidth: isSelected ? 2.0 : 0.75
                                            )
                                    )
                                    .scaleEffect(isSelected ? 1.15 : 1.0)
                                    .padding(2)
                                    .overlay(
                                        Circle()
                                            .stroke(isSelected ? DesignTokens.Aurora.mid.color : Color.clear, lineWidth: 1.5)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // ⭐2 Stroke preset segmented picker
                PinSegmentedControl(
                    options: strokeOptions,
                    selection: $vm.strokePresetIndex,
                    compact: true
                )
            }

            Divider().frame(height: 18)

            // One-Click Privacy Redaction button (M; right-click for scope & solid style)
            Button {
                vm.performPrivacyRedaction(locale: locale)
            } label: {
                HStack(spacing: 4) {
                    if vm.isPrivacyScanning {
                        ProgressView().controlSize(.mini)
                    } else {
                        PinVectorIconView(
                            spec: PinVectorIcons.redact,
                            size: 13.5,
                            color: vm.hasPrivacyMasks ? DesignTokens.Theme.Text.onAccent.color : DesignTokens.Theme.Text.primary.color
                        )
                    }
                }
                .foregroundColor(vm.hasPrivacyMasks ? DesignTokens.Theme.Text.onAccent.color : DesignTokens.Theme.Text.primary.color)
                .frame(width: 28, height: 26)
                .background {
                    if vm.hasPrivacyMasks {
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.control - 1, style: .continuous)
                            .fill(DesignTokens.Aurora.swiftUIGradient)
                    } else {
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.control - 1, style: .continuous)
                            .fill(Color.clear)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("m", modifiers: [])
            .help(locale.str(L10n.Capture.actionPrivacy))
            .contextMenu {
                Button(locale.str(L10n.Capture.privacyMenuAll)) {
                    vm.performPrivacyRedaction(locale: locale, includeText: true, includeAvatars: true, replaceExisting: true)
                }
                Button(locale.str(L10n.Capture.privacyMenuTextOnly)) {
                    vm.performPrivacyRedaction(locale: locale, includeText: true, includeAvatars: false, replaceExisting: true)
                }
                Button(locale.str(L10n.Capture.privacyMenuAvatarsOnly)) {
                    vm.performPrivacyRedaction(locale: locale, includeText: false, includeAvatars: true, replaceExisting: true)
                }
                Divider()
                Button {
                    vm.toggleSolidPrivacyMasks()
                } label: {
                    if vm.solidPrivacyMasks {
                        Label(locale.str(L10n.Capture.privacyMenuSolid), systemImage: "checkmark")
                    } else {
                        Text(locale.str(L10n.Capture.privacyMenuSolid))
                    }
                }
            }

            // OCR toggle button
            Button {
                vm.toggleOcr()
            } label: {
                HStack(spacing: 4) {
                    if vm.isOcrLoading {
                        ProgressView().controlSize(.mini)
                    } else {
                        PinVectorIconView(
                            spec: PinVectorIcons.ocr,
                            size: 13.5,
                            color: vm.isOcrActive ? DesignTokens.Theme.Text.onAccent.color : DesignTokens.Theme.Text.primary.color
                        )
                    }
                    Text("OCR")
                        .font(.system(size: 11.5, weight: .semibold))
                        .fixedSize()
                }
                .foregroundColor(vm.isOcrActive ? DesignTokens.Theme.Text.onAccent.color : DesignTokens.Theme.Text.primary.color)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background {
                    if vm.isOcrActive {
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.control - 1, style: .continuous)
                            .fill(DesignTokens.Aurora.swiftUIGradient)
                    } else {
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.control - 1, style: .continuous)
                            .fill(Color.clear)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("o", modifiers: [])
            .help(locale.str(L10n.Editor.toolOcr))

            Divider().frame(height: 18)

            // Undo / Redo (empty triggers shake) / Reset
            HStack(spacing: 2) {
                PinActionIconButton(
                    spec: PinVectorIcons.undo,
                    size: 13.5,
                    hitSize: 26,
                    help: locale.str(L10n.Editor.undo)
                ) {
                    if vm.canUndo {
                        vm.undo()
                    } else {
                        withAnimation(.easeOut(duration: DesignTokens.Motion.Duration.instant * 3)) {
                            undoShake += 1
                        }
                    }
                }
                .opacity(vm.canUndo ? 1 : 0.4)
                .modifier(PinShakeEffect(amplitude: 4, shakesPerUnit: 3, animatableData: undoShake))
                .keyboardShortcut("z", modifiers: .command)

                PinActionIconButton(
                    spec: PinVectorIcons.redo,
                    size: 13.5,
                    hitSize: 26,
                    help: locale.str(L10n.Editor.redo)
                ) {
                    if vm.canRedo {
                        vm.redo()
                    } else {
                        withAnimation(.easeOut(duration: DesignTokens.Motion.Duration.instant * 3)) {
                            redoShake += 1
                        }
                    }
                }
                .opacity(vm.canRedo ? 1 : 0.4)
                .modifier(PinShakeEffect(amplitude: 4, shakesPerUnit: 3, animatableData: redoShake))
                .keyboardShortcut("z", modifiers: [.command, .shift])

                PinActionIconButton(
                    spec: PinVectorIcons.reset,
                    size: 13,
                    hitSize: 26,
                    help: locale.str(L10n.Editor.reset)
                ) {
                    vm.resetAnnotations()
                }
                .opacity(vm.canUndo ? 1 : 0.4)
                .disabled(!vm.canUndo)
            }
        }
        .padding(.horizontal, DesignTokens.Space.s3)
        .padding(.vertical, 6)
        .fixedSize(horizontal: true, vertical: false)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule()
                .stroke(DesignTokens.Theme.Border.strong.color, lineWidth: 0.75)
        )
        .shadow(
            color: Color.black.opacity(DesignTokens.Shadow.float.opacity),
            radius: DesignTokens.Shadow.float.blur / 2,
            y: DesignTokens.Shadow.float.y
        )
    }

    private func selectTool(_ tool: AnnotationTool) {
        if vm.isOcrActive { vm.toggleOcr() }
        if PinMotion.isOff {
            vm.activeTool = tool
        } else {
            withAnimation(PinMotion.resolved(DesignTokens.Motion.Spring.snappy)) {
                vm.activeTool = tool
            }
        }
    }

    // MARK: - Bottom Action Bar

    private var bottomActionBar: some View {
        HStack(spacing: DesignTokens.Space.s2) {
            Text(vm.statusText)
                .font(DesignTokens.TypeScale.caption.swiftUIFont)
                .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: DesignTokens.Space.s3)

            Button {
                vm.sendToTranslate()
            } label: {
                Label(locale.str(L10n.Editor.btnTranslate), systemImage: PinClipIcons.translate)
                    .fixedSize()
            }
            .controlSize(.regular)

            Button {
                vm.sendToPin()
            } label: {
                Label(locale.str(L10n.Editor.btnPin), systemImage: PinClipIcons.pin)
                    .fixedSize()
            }
            .controlSize(.regular)
            .keyboardShortcut("p", modifiers: [])
            .help(locale.str(L10n.Editor.btnPin))

            Button {
                vm.saveToDesktop()
            } label: {
                Label(locale.str(L10n.Editor.btnSave), systemImage: PinClipIcons.save)
                    .fixedSize()
            }
            .controlSize(.regular)
            .keyboardShortcut("s", modifiers: .command)
            .help(locale.str(L10n.Editor.btnSaveDesktop))

            Button {
                vm.copyAndClose()
            } label: {
                HStack(spacing: 5) {
                    PinCheckMorphVectorIcon(
                        spec: PinVectorIcons.copy,
                        isChecked: copyMorph.isChecked,
                        size: 13,
                        normalColor: DesignTokens.Theme.Text.onAccent.color
                    )
                    Text(locale.str(L10n.Editor.btnCopyDone))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(DesignTokens.Theme.Text.onAccent.color)
                        .fixedSize()
                }
                .padding(.horizontal, DesignTokens.Space.s3)
                .frame(height: 26)
                .background(DesignTokens.Aurora.swiftUIGradient, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: [])
            .help(locale.str(L10n.Editor.btnCopyDone))
        }
        .padding(.horizontal, DesignTokens.Space.s4)
        .padding(.vertical, 10)
        .background(VisualEffectView(material: .headerView, blendingMode: .withinWindow))
    }
}
