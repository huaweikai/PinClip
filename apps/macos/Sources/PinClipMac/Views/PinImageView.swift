import AppKit
import SwiftUI

struct PinImageView: View {
    static let glowPadding: CGFloat = 18
    static let translateBarHeight: CGFloat = 34
    static let translateBarSpacing: CGFloat = 8
    static let translateBarTotalHeight: CGFloat = translateBarHeight + translateBarSpacing
    static let minTranslateWidth: CGFloat = 380

    @ObservedObject var vm: PinViewModel
    @ObservedObject var locale: ThemeLocaleService
    @StateObject private var copyMorph = PinCheckMorphState()
    @StateObject private var translateCopyMorph = PinCheckMorphState()

    @State private var isHovering: Bool = false
    @State private var showToolbar: Bool = false
    @State private var toolbarHideWorkItem: DispatchWorkItem?
    @State private var liveTextHoverWorkItem: DispatchWorkItem?

    // ⭐1 Pin Drop landing bounce & corner pin badge pop
    @State private var dropScale: CGFloat = 1.0
    @State private var showPinDropBadge: Bool = false
    @State private var pinBadgeWorkItem: DispatchWorkItem?

    private var showAuroraGlow: Bool {
        locale.pinFocusGlow && (vm.isFocused || isHovering || vm.isDragging)
    }

    var body: some View {
        GeometryReader { geo in
            let availW = max(1, geo.size.width - Self.glowPadding * 2)
            let topBarSpace: CGFloat = vm.isTranslateActive ? Self.translateBarTotalHeight : 0
            let availH = max(1, geo.size.height - Self.glowPadding * 2 - topBarSpace)

            let imageW = min(availW, max(1, round(vm.baseImageSize.width * vm.zoom)))
            let imageH = min(availH, max(1, round(vm.baseImageSize.height * vm.zoom)))
            let compactToolbar = imageW < 215
            let cornerRadius = DesignTokens.Radius.pinWindow
            let shadowSpec = vm.isDragging ? DesignTokens.Shadow.dragging : DesignTokens.Shadow.lifted

            VStack(spacing: Self.translateBarSpacing) {
                if vm.isTranslateActive {
                    inlineTranslateBar
                        .frame(height: Self.translateBarHeight)
                        .opacity(vm.isClickThrough ? 0 : 1)
                        .allowsHitTesting(!vm.isClickThrough)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                imageStage(
                    width: imageW,
                    height: imageH,
                    compactToolbar: compactToolbar,
                    cornerRadius: cornerRadius,
                    shadowSpec: shadowSpec
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(Self.glowPadding)
            .animation(PinMotion.resolvedFade, value: showAuroraGlow)
            .animation(PinMotion.resolved(DesignTokens.Motion.Spring.snappy), value: vm.isTranslateActive)
            .animation(PinMotion.resolved(DesignTokens.Motion.Spring.bouncy), value: vm.toastText)
            .onHover { hovering in
                handleHoverChange(hovering)
            }
            .onAppear {
                playPinDropLanding()
                vm.onAppear()
            }
            .onDisappear {
                toolbarHideWorkItem?.cancel()
                liveTextHoverWorkItem?.cancel()
                pinBadgeWorkItem?.cancel()
                copyMorph.reset()
                translateCopyMorph.reset()
                vm.onDisappear()
            }
            .onChange(of: vm.isLiveTextInteractive) { isInteractive in
                if isInteractive, vm.isOcrSelectMode || isHovering {
                    vm.startSilentLiveText()
                }
            }
            .onChange(of: vm.copySuccessCounter) { _ in
                copyMorph.trigger()
            }
            .onChange(of: vm.translateCopyCounter) { _ in
                translateCopyMorph.trigger()
            }
        }
    }

    // MARK: - Main Image Stage (Live Text + In-Place Translation Overlay)

    private func imageStage(
        width: CGFloat,
        height: CGFloat,
        compactToolbar: Bool,
        cornerRadius: CGFloat,
        shadowSpec: ShadowSpec
    ) -> some View {
        let showScanBeam = vm.showOcrScanBeam || vm.isTranslating

        return PinLiveTextImageSurface(
            image: vm.image,
            blocks: vm.liveTextBlocks,
            liveTextEnabled: vm.isLiveTextInteractive,
            lockTextSelection: vm.isOcrSelectMode,
            glowPadding: Self.glowPadding,
            isChinese: locale.isChinese,
            handle: vm.liveTextHandle,
            onDoubleClick: { vm.close() },
            onDragChanged: { dragging in
                if PinMotion.allowsTransform {
                    withAnimation(PinMotion.resolved(DesignTokens.Motion.Spring.bouncy)) {
                        vm.isDragging = dragging
                    }
                } else {
                    vm.isDragging = dragging
                }
            },
            onCopyText: { _ in
                vm.notifyCopiedSnippet()
            },
            appendContextMenuItems: { [weak vm] menu in
                vm?.appendContextMenuItems(to: menu)
            }
        )
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        // In-place translated text blocks overlay (when translation mode is active and viewing translated)
        .overlay {
            if vm.isTranslateActive && vm.showTranslatedOverlay, let res = vm.translationResult {
                translatedBlocksOverlay(blocks: res.blocks, width: width, height: height)
                    .id(vm.translationRevision)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        }
        // ⭐3 Aurora Scan Beam during explicit OCR wait or image translation
        .overlay {
            if showScanBeam {
                PinScanBeamView(isActive: showScanBeam)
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
            if !vm.isClickThrough && (showToolbar || showScanBeam) {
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
        .contextMenu {
            if !vm.isClickThrough {
                Button(locale.str(L10n.Pin.rotate)) { vm.rotateClockwise90() }
                Button(locale.str(L10n.Pin.flipH)) { vm.flipHorizontal() }
                Divider()
                Button(locale.str(L10n.Pin.annotate)) { vm.openAnnotateEditor() }
                Button(locale.str(L10n.Pin.ocrRescan)) { vm.rescanOcr() }
                Button(locale.str(L10n.Pin.copyTableTsv)) { vm.copyAsTable(.tsv) }
                Button(locale.str(L10n.Pin.copyTableMd)) { vm.copyAsTable(.markdown) }
                Divider()
                Button(locale.str(L10n.Pin.copy)) { vm.copyImage() }
                Button(locale.str(L10n.Pin.save)) { vm.saveToDesktop() }
                Divider()
                Button(locale.str(L10n.Pin.close)) { vm.close() }
            }
        }
    }

    // MARK: - Inline L2 Glass Translation Control Bar (Above Image)

    private var inlineTranslateBar: some View {
        HStack(spacing: 6) {
            // Original / Translated toggle
            HStack(spacing: 2) {
                translateModePill(
                    title: locale.str(L10n.Pin.translateTranslated),
                    active: vm.showTranslatedOverlay
                ) {
                    vm.showTranslatedOverlay = true
                }
                translateModePill(
                    title: locale.str(L10n.Pin.translateOriginal),
                    active: !vm.showTranslatedOverlay
                ) {
                    vm.showTranslatedOverlay = false
                }
            }
            .padding(2)
            .background(Color.white.opacity(0.10), in: Capsule())

            Divider()
                .frame(height: 14)
                .background(Color.white.opacity(0.22))

            // Compact engine picker
            Menu {
                ForEach(vm.plugins) { plugin in
                    Button {
                        vm.selectedProviderId = plugin.id
                        vm.handleProviderOrLanguageChanged()
                    } label: {
                        if vm.selectedProviderId == plugin.id {
                            Label(plugin.name, systemImage: "checkmark")
                        } else {
                            Text(plugin.name)
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(currentProviderName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.65))
                }
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(Color.white.opacity(0.10), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            // Compact target language picker
            Menu {
                targetLangMenuItem(code: "auto", label: locale.str(L10n.Translate.targetAuto))
                targetLangMenuItem(code: "zh-CN", label: "简体中文")
                targetLangMenuItem(code: "en", label: "English")
                targetLangMenuItem(code: "ja", label: "日本語")
                targetLangMenuItem(code: "ko", label: "한국어")
            } label: {
                HStack(spacing: 3) {
                    Text(currentTargetLangLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.65))
                }
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(Color.white.opacity(0.10), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            if vm.isTranslating {
                ProgressView()
                    .controlSize(.mini)
                    .colorScheme(.dark)
            } else if vm.translationResult != nil {
                // Copy all translated text button with ⭐5 Check Morph
                Button {
                    vm.copyAllTranslatedText()
                } label: {
                    HStack(spacing: 4) {
                        PinCheckMorphVectorIcon(
                            spec: PinVectorIcons.copy,
                            isChecked: translateCopyMorph.isChecked,
                            size: 11.5,
                            normalColor: .white.opacity(0.92)
                        )
                        Text(locale.str(L10n.Translate.copyAll))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(
                                translateCopyMorph.isChecked
                                    ? DesignTokens.Theme.Status.success.color
                                    : .white.opacity(0.92)
                            )
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(Color.white.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            // Exit translation mode back to pure Pin preview
            PinActionIconButton(
                spec: PinVectorIcons.close,
                size: 10.5,
                hitSize: 22,
                cornerRadius: 11,
                tone: .darkGlass,
                help: locale.str(L10n.Pin.translateClose)
            ) {
                vm.closeTranslate()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.82), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.75))
        .shadow(
            color: Color.black.opacity(DesignTokens.Shadow.float.opacity),
            radius: DesignTokens.Shadow.float.blur / 2,
            y: DesignTokens.Shadow.float.y / 2
        )
        .fixedSize()
    }

    private func translateModePill(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .medium))
                .foregroundColor(active ? .white : .white.opacity(0.72))
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background {
                    if active {
                        Capsule().fill(DesignTokens.Aurora.swiftUIGradient)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    private func targetLangMenuItem(code: String, label: String) -> some View {
        Button {
            vm.targetLang = code
            vm.handleProviderOrLanguageChanged()
        } label: {
            if vm.targetLang == code {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }

    private var currentProviderName: String {
        if let id = vm.selectedProviderId,
           let match = vm.plugins.first(where: { $0.id == id }) {
            return match.name
        }
        return vm.plugins.first?.name ?? locale.str(L10n.Translate.engine)
    }

    private var currentTargetLangLabel: String {
        switch vm.targetLang {
        case "zh-CN": return "中文"
        case "en": return "EN"
        case "ja": return "日本語"
        case "ko": return "한국어"
        default: return locale.str(L10n.Settings.langAuto)
        }
    }

    // MARK: - In-Place Translated Text Blocks Overlay

    private func translatedBlocksOverlay(blocks: [TranslatedBlock], width: CGFloat, height: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(blocks.enumerated()), id: \.element.id) { idx, blk in
                let boxW = max(24, blk.width * width)
                let boxH = max(14, blk.height * height)
                let cx = (blk.x + blk.width / 2) * width
                let cy = (blk.y + blk.height / 2) * height

                Text(blk.translated)
                    .font(.system(size: max(9, min(boxH * 0.72, 22))))
                    .lineLimit(nil)
                    .minimumScaleFactor(0.55)
                    .foregroundColor(Self.parseColor(blk.text_color, fallback: .white))
                    .textSelection(.enabled)
                    .padding(.horizontal, 3)
                    .padding(.vertical, 1)
                    .frame(minWidth: boxW, minHeight: boxH, alignment: .leading)
                    .background(
                        Self.parseColor(blk.bg_color, fallback: Color.black.opacity(0.88)),
                        in: RoundedRectangle(cornerRadius: 3, style: .continuous)
                    )
                    .position(x: cx, y: cy)
                    .pinStaggerReveal(index: idx, maxAnimated: 20, yOffset: 3)
                    .contextMenu {
                        Button(locale.str(L10n.Common.copy)) {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(blk.translated, forType: .string)
                            vm.notifyCopiedSnippet()
                        }
                    }
            }
        }
        .frame(width: width, height: height)
    }

    private static func parseColor(_ raw: String, fallback: Color) -> Color {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#"), s.count == 7, let hex = UInt32(s.dropFirst(), radix: 16) {
            let r = Double((hex >> 16) & 0xFF) / 255.0
            let g = Double((hex >> 8) & 0xFF) / 255.0
            let b = Double(hex & 0xFF) / 255.0
            return Color(red: r, green: g, blue: b)
        }
        if s.hasPrefix("rgba("), s.hasSuffix(")") {
            let inner = s.dropFirst(5).dropLast()
            let comps = inner.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if comps.count == 4 {
                return Color(red: comps[0] / 255.0, green: comps[1] / 255.0, blue: comps[2] / 255.0, opacity: comps[3])
            }
        }
        return fallback
    }

    // MARK: - Animations & Hover Toolbar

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
        liveTextHoverWorkItem?.cancel()
        liveTextHoverWorkItem = nil

        if hovering {
            if PinMotion.isOff {
                showToolbar = true
            } else {
                withAnimation(PinMotion.fast) {
                    showToolbar = true
                }
            }
            if vm.isLiveTextInteractive && vm.liveTextTranscript == nil {
                let liveWork = DispatchWorkItem { [weak vm] in
                    guard let vm, vm.isLiveTextInteractive else { return }
                    vm.startSilentLiveText()
                }
                liveTextHoverWorkItem = liveWork
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: liveWork)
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
                active: vm.isOcrSelectMode,
                isLoading: vm.showOcrScanBeam,
                help: [locale.str(L10n.Pin.toggleOcr), locale.str(L10n.Pin.ocrRescanHelp)].joined(separator: "\n")
            ) { vm.toggleOcrSelectMode() }
                .contextMenu {
                    Button(locale.str(L10n.Pin.ocrRescan)) { vm.rescanOcr() }
                    Divider()
                    Button(locale.str(L10n.Pin.copyTableTsv)) { vm.copyAsTable(.tsv) }
                    Button(locale.str(L10n.Pin.copyTableMd)) { vm.copyAsTable(.markdown) }
                }

            PinActionIconButton(
                spec: PinVectorIcons.translate,
                size: iconSz,
                hitSize: hitSz,
                cornerRadius: hitSz * 0.5,
                tone: .darkGlass,
                active: vm.isTranslateActive,
                isLoading: vm.isTranslating,
                help: locale.str(L10n.Pin.translateToggle)
            ) { vm.toggleTranslate() }

            if !compact {
                PinActionIconButton(
                    spec: PinVectorIcons.edit,
                    size: iconSz,
                    hitSize: hitSz,
                    cornerRadius: hitSz * 0.5,
                    tone: .darkGlass,
                    help: locale.str(L10n.Pin.annotate)
                ) { vm.openAnnotateEditor() }
            }

            // ⭐5 Copy image button with Vector Check Morph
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
