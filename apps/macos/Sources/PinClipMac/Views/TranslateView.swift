import AppKit
import SwiftUI

struct TranslateView: View {
    @ObservedObject var vm: TranslateViewModel
    @ObservedObject var locale: ThemeLocaleService
    @ObservedObject private var speech: SpeechService
    @StateObject private var textCopyMorph = PinCheckMorphState()
    @StateObject private var imageCopyMorph = PinCheckMorphState()

    init(vm: TranslateViewModel, locale: ThemeLocaleService) {
        self.vm = vm
        self.locale = locale
        self._speech = ObservedObject(wrappedValue: vm.speech)
    }

    @State private var errorShake: CGFloat = 0

    private var imageViewModeOptions: [PinSegmentedOption<Int>] {
        [
            PinSegmentedOption(value: 0, title: locale.str(L10n.Translate.modeOverlay)),
            PinSegmentedOption(value: 1, title: locale.str(L10n.Translate.modeLivetext)),
            PinSegmentedOption(value: 2, title: locale.str(L10n.Translate.modeBilingual))
        ]
    }

    private var sceneOptions: [PinSegmentedOption<String>] {
        [
            PinSegmentedOption(value: "standard", title: locale.str(L10n.Translate.sceneStandard)),
            PinSegmentedOption(value: "polish", title: locale.str(L10n.Translate.scenePolish)),
            PinSegmentedOption(value: "tech_doc", title: locale.str(L10n.Translate.sceneTechDoc)),
            PinSegmentedOption(value: "explain_code", title: locale.str(L10n.Translate.sceneExplainCode))
        ]
    }

    var body: some View {
        ZStack {
            VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
                .ignoresSafeArea()

            VStack(spacing: DesignTokens.Space.s3) {
                headerBar

                if vm.imagePath != nil {
                    imageModeView
                } else {
                    textModeView
                }

                footerBar
            }
            .padding(DesignTokens.Space.s4)
        }
        .overlay(alignment: .bottom) {
            if let hud = vm.hudL10n {
                PinHUDView(text: locale.str(hud), icon: "checkmark.circle.fill")
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(PinMotion.resolved(DesignTokens.Motion.Spring.bouncy), value: vm.hudL10n?.en)
        .frame(minWidth: 620, minHeight: 480)
        .onChange(of: vm.errorCounter) { _ in
            guard PinMotion.allowsTransform else { return }
            withAnimation(.easeOut(duration: DesignTokens.Motion.Duration.instant * 3)) {
                errorShake += 1
            }
        }
        .onDisappear {
            textCopyMorph.reset()
            imageCopyMorph.reset()
        }
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack(spacing: DesignTokens.Space.s2) {
            Picker(locale.str(L10n.Translate.engine), selection: $vm.selectedProviderId) {
                ForEach(vm.plugins) { plugin in
                    Text(plugin.name).tag(Optional(plugin.id))
                }
            }
            .labelsHidden()
            .frame(width: 135)
            .disabled(vm.compareMode && vm.imagePath == nil)
            .opacity((vm.compareMode && vm.imagePath == nil) ? 0.5 : 1)
            .onChange(of: vm.selectedProviderId) { _ in
                if vm.imageResult != nil || !vm.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    vm.runPrimaryAction()
                }
            }

            if vm.imagePath == nil {
                Button {
                    guard vm.canCompare else { return }
                    vm.compareMode.toggle()
                    if !vm.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        vm.translateCurrentText()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: PinClipIcons.compare)
                            .font(.system(size: 11, weight: .semibold))
                        Text(locale.str(L10n.Translate.compareToggle))
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundColor(
                        vm.compareMode
                            ? DesignTokens.Theme.Accent.fg.color
                            : DesignTokens.Theme.Text.secondary.color
                    )
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        vm.compareMode
                            ? DesignTokens.Theme.Accent.soft.color
                            : DesignTokens.Theme.Control.track.color,
                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control - 2, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.control - 2, style: .continuous)
                            .stroke(
                                vm.compareMode
                                    ? DesignTokens.Theme.Accent.fg.color.opacity(0.45)
                                    : DesignTokens.Theme.Border.hairline.color,
                                lineWidth: 0.75
                            )
                    )
                }
                .buttonStyle(.plain)
                .disabled(!vm.canCompare)
                .opacity(vm.canCompare ? 1 : 0.45)
                .help(locale.str(vm.canCompare ? L10n.Translate.compareTooltip : L10n.Translate.compareNeedTwo))
            }

            // Auto-detect source badge -> Target language picker
            HStack(spacing: 5) {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DesignTokens.Aurora.swiftUIGradient)
                    Text(sourceDetectLabel)
                        .font(DesignTokens.TypeScale.caption.swiftUIFont)
                        .foregroundColor(DesignTokens.Theme.Text.primary.color)
                        .lineLimit(1)
                }
                .padding(.horizontal, DesignTokens.Space.s2)
                .padding(.vertical, 4)
                .background(
                    DesignTokens.Theme.Control.track.color,
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control - 2, style: .continuous)
                )

                Image(systemName: "arrow.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(DesignTokens.Theme.Text.secondary.color)

                Picker(locale.str(L10n.Translate.targetLang), selection: $vm.targetLang) {
                    Text(locale.str(L10n.Translate.targetAuto)).tag("auto")
                    Text("简体中文").tag("zh-CN")
                    Text("English").tag("en")
                    Text("日本語").tag("ja")
                    Text("한국어").tag("ko")
                }
                .labelsHidden()
                .frame(width: 118)
                .onChange(of: vm.targetLang) { _ in
                    if vm.imageResult != nil || !vm.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        vm.runPrimaryAction()
                    }
                }
            }

            Spacer()

            if vm.isLoading || vm.isStreaming {
                ProgressView().controlSize(.small)
            }

            Button {
                vm.runPrimaryAction()
            } label: {
                Text(locale.str(L10n.Translate.action))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(DesignTokens.Theme.Text.onAccent.color)
                    .padding(.horizontal, DesignTokens.Space.s3)
                    .frame(height: 26)
                    .background(
                        DesignTokens.Aurora.swiftUIGradient,
                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: .command)
        }
    }

    // MARK: - Footer / Error Banner

    private var footerBar: some View {
        HStack {
            if let err = vm.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(DesignTokens.Theme.Status.danger.color)
                    Text(err)
                        .font(DesignTokens.TypeScale.caption.swiftUIFont)
                        .foregroundColor(DesignTokens.Theme.Status.danger.color)
                        .lineLimit(2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    DesignTokens.Theme.Status.dangerSoft.color,
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                        .stroke(DesignTokens.Theme.Status.danger.color.opacity(0.32), lineWidth: 0.75)
                )
                .modifier(PinShakeEffect(amplitude: 5, shakesPerUnit: 3, animatableData: errorShake))
                .transition(.opacity)
            } else {
                Text(footerStatusText)
                    .font(DesignTokens.TypeScale.caption.swiftUIFont)
                    .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                Spacer()
            }
        }
        .animation(PinMotion.resolvedFade, value: vm.errorMessage)
    }

    private var sourceDetectLabel: String {
        let base = locale.str(L10n.Translate.sourceAuto)
        if let det = vm.detectedSourceLang, !det.isEmpty {
            return "\(base) · \(TranslateViewModel.localizedLangName(det, locale: locale))"
        }
        return base
    }

    private var footerStatusText: String {
        if let notice = vm.noticeL10n {
            return locale.str(notice)
        }
        if vm.isStreaming {
            return locale.str(vm.translatedText.isEmpty ? L10n.Translate.loadingText : L10n.Translate.streaming)
        }
        let src = vm.detectedSourceLang.map { TranslateViewModel.localizedLangName($0, locale: locale) }
            ?? locale.str(L10n.Translate.sourceAuto)
        let tgt = vm.resolvedTargetLang.map { TranslateViewModel.localizedLangName($0, locale: locale) }
            ?? vm.targetLang
        if vm.compareMode && !vm.multiResults.isEmpty {
            return "\(locale.str(L10n.Translate.compareToggle)) (\(vm.multiResults.count)) · \(src) → \(tgt)"
        }
        guard let provider = vm.lastProviderId else {
            return ""
        }
        let providerLabel: String
        if let from = vm.fallbackFromProviderId {
            let fromName = vm.providerDisplayName(from)
            let toName = vm.providerDisplayName(provider)
            providerLabel = "\(locale.str(L10n.Translate.fallbackPrefix))\(fromName) → \(toName)"
        } else {
            providerLabel = vm.providerDisplayName(provider)
        }
        if let blocks = vm.imageResult?.blocks {
            return "\(providerLabel) · \(blocks.count) \(locale.str(L10n.Translate.blocksUnit)) · \(src) → \(tgt)"
        }
        return "\(providerLabel) · \(src) → \(tgt)"
    }

    // MARK: - Text Mode

    private var textModeView: some View {
        VStack(spacing: DesignTokens.Space.s2) {
            // Scene Mode pill bar
            HStack(spacing: 8) {
                PinSegmentedControl(
                    options: sceneOptions,
                    selection: $vm.scene,
                    compact: true,
                    onSelect: { _ in
                        if !vm.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            vm.translateCurrentText()
                        }
                    }
                )
                .fixedSize()

                if vm.showLlmSceneHint {
                    Text(locale.str(L10n.Translate.sceneLlmHint))
                        .font(.system(size: 11))
                        .foregroundColor(DesignTokens.Theme.Status.warning.color)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }

            ZStack(alignment: .topTrailing) {
                TextEditor(text: $vm.sourceText)
                    .font(.system(size: 14))
                    .scrollContentBackground(.hidden)
                    .padding(DesignTokens.Space.s2)
                    .padding(.trailing, 26)
                    .background(
                        DesignTokens.Theme.Card.rest.color,
                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                            .stroke(DesignTokens.Theme.Border.hairline.color, lineWidth: 0.75)
                    )
                    .frame(minHeight: 96, maxHeight: vm.compareMode ? 120 : 180)

                if !vm.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let isSpeakingSrc = speech.activeTarget == .source
                    Button {
                        vm.toggleSpeakSource()
                    } label: {
                        Image(systemName: isSpeakingSrc ? PinClipIcons.speakStop : PinClipIcons.speak)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(
                                isSpeakingSrc
                                    ? DesignTokens.Theme.Accent.fg.color
                                    : DesignTokens.Theme.Text.secondary.color
                            )
                            .frame(width: 24, height: 24)
                            .background(
                                (isSpeakingSrc ? DesignTokens.Theme.Accent.soft.color : DesignTokens.Theme.Control.track.color),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(locale.str(isSpeakingSrc ? L10n.Translate.speakStop : L10n.Translate.speakSource))
                    .padding(8)
                }
            }

            if vm.compareMode && vm.canCompare {
                compareResultsView
            } else {
                singleResultCard
            }
        }
    }

    private var compareResultsView: some View {
        Group {
            if vm.isLoading {
                VStack(alignment: .leading, spacing: 8) {
                    PinSkeletonView(lineCount: 3)
                    Spacer(minLength: 0)
                }
                .padding(DesignTokens.Space.s3)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    DesignTokens.Theme.Card.rest.color,
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                        .stroke(DesignTokens.Theme.Border.hairline.color, lineWidth: 0.75)
                )
            } else {
                ScrollView {
                    VStack(spacing: DesignTokens.Space.s2) {
                        ForEach(vm.multiResults) { item in
                            compareCard(item)
                        }
                    }
                }
            }
        }
    }

    private func compareCard(_ item: MultiTranslateItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(item.provider_name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(DesignTokens.Theme.Text.primary.color)
                Text("\(item.duration_ms)ms")
                    .font(DesignTokens.TypeScale.mono.swiftUIFont)
                    .foregroundColor(DesignTokens.Theme.Text.tertiary.color)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        DesignTokens.Theme.Control.track.color,
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    )
                Spacer()

                if let text = item.translated_text, !text.isEmpty {
                    Button {
                        vm.toggleSpeakSpecificResult(text, lang: item.resolved_target_lang)
                    } label: {
                        Image(systemName: PinClipIcons.speak)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                            .frame(width: 22, height: 20)
                            .background(DesignTokens.Theme.Control.track.color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(locale.str(L10n.Translate.speakResult))

                    Button {
                        vm.pinSpecificText(text)
                    } label: {
                        Image(systemName: PinClipIcons.pin)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                            .frame(width: 22, height: 20)
                            .background(DesignTokens.Theme.Control.track.color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(locale.str(L10n.Translate.pinTooltip))

                    Button {
                        vm.replaceOriginalWith(text)
                    } label: {
                        Text(locale.str(L10n.Translate.replaceOriginal))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(DesignTokens.Theme.Accent.fg.color)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(DesignTokens.Theme.Accent.soft.color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(locale.str(L10n.Translate.replaceTooltipMac))

                    Button {
                        vm.copySpecificText(text)
                    } label: {
                        Text(locale.str(L10n.Common.copy))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(DesignTokens.Theme.Control.track.color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            if let err = item.error {
                Text(err)
                    .font(DesignTokens.TypeScale.caption.swiftUIFont)
                    .foregroundColor(DesignTokens.Theme.Status.danger.color)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let text = item.translated_text {
                Text(text)
                    .font(.system(size: 13.5))
                    .foregroundColor(DesignTokens.Theme.Text.primary.color)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(DesignTokens.Space.s3)
        .background(
            DesignTokens.Theme.Card.rest.color,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .stroke(DesignTokens.Theme.Border.hairline.color, lineWidth: 0.75)
        )
    }

    private var singleResultCard: some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(locale.str(L10n.Translate.resultLabel))
                        .font(DesignTokens.TypeScale.caption.swiftUIFont)
                        .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                    if let phonetic = vm.dictionary?.phonetic, !phonetic.isEmpty {
                        Text("/\(phonetic)/")
                            .font(DesignTokens.TypeScale.mono.swiftUIFont)
                            .foregroundColor(DesignTokens.Theme.Accent.fg.color)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(
                                DesignTokens.Theme.Accent.soft.color,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                    }
                    Spacer()

                    let isSpeakingRes = speech.activeTarget == .result
                    Button {
                        vm.toggleSpeakResult()
                    } label: {
                        Image(systemName: isSpeakingRes ? PinClipIcons.speakStop : PinClipIcons.speak)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(
                                isSpeakingRes
                                    ? DesignTokens.Theme.Accent.fg.color
                                    : DesignTokens.Theme.Text.secondary.color
                            )
                            .frame(width: 24, height: 22)
                            .background(
                                (isSpeakingRes ? DesignTokens.Theme.Accent.soft.color : DesignTokens.Theme.Control.track.color),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.translatedText.isEmpty)
                    .help(locale.str(isSpeakingRes ? L10n.Translate.speakStop : L10n.Translate.speakResult))

                    if vm.currentHistoryId != nil {
                        Button {
                            vm.toggleStarCurrent()
                        } label: {
                            Image(systemName: vm.isCurrentStarred ? PinClipIcons.starFilled : PinClipIcons.star)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(
                                    vm.isCurrentStarred
                                        ? DesignTokens.Theme.Status.warning.color
                                        : DesignTokens.Theme.Text.secondary.color
                                )
                                .frame(width: 24, height: 22)
                                .background(
                                    (vm.isCurrentStarred ? DesignTokens.Theme.Status.warningSoft.color : DesignTokens.Theme.Control.track.color),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(locale.str(vm.isCurrentStarred ? L10n.Translate.starRemove : L10n.Translate.starAdd))
                    }

                    Button {
                        vm.pinTranslatedResult()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: PinClipIcons.pin)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                            Text(locale.str(L10n.Translate.pinResult))
                                .font(DesignTokens.TypeScale.caption.swiftUIFont)
                                .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            DesignTokens.Theme.Control.track.color,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.translatedText.isEmpty)
                    .help(locale.str(L10n.Translate.pinTooltip))

                    Button {
                        vm.replaceOriginalWithTranslated()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: PinClipIcons.replace)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(DesignTokens.Theme.Accent.fg.color)
                            Text(locale.str(L10n.Translate.replaceOriginal))
                                .font(DesignTokens.TypeScale.caption.swiftUIFont)
                                .foregroundColor(DesignTokens.Theme.Accent.fg.color)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            DesignTokens.Theme.Accent.soft.color,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.translatedText.isEmpty)
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .help(locale.str(L10n.Translate.replaceTooltipMac))

                    Button {
                        guard !vm.translatedText.isEmpty else { return }
                        vm.copyTranslatedText()
                        textCopyMorph.trigger()
                    } label: {
                        HStack(spacing: 5) {
                            PinCheckMorphVectorIcon(
                                spec: PinVectorIcons.copy,
                                isChecked: textCopyMorph.isChecked,
                                size: 12.5,
                                normalColor: DesignTokens.Theme.Text.secondary.color
                            )
                            Text(locale.str(L10n.Common.copy))
                                .font(DesignTokens.TypeScale.caption.swiftUIFont)
                                .foregroundColor(
                                    textCopyMorph.isChecked
                                        ? DesignTokens.Theme.Status.success.color
                                        : DesignTokens.Theme.Text.secondary.color
                                )
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            DesignTokens.Theme.Control.track.color,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.translatedText.isEmpty)
                }

                if vm.isLoading && vm.translatedText.isEmpty {
                    PinSkeletonView(lineCount: 3)
                        .padding(.top, 6)
                    Spacer(minLength: 0)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(vm.translatedText)
                                .font(.system(size: 14.5))
                                .foregroundColor(DesignTokens.Theme.Text.primary.color)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(vm.resultRevision)
                                .pinStaggerReveal(index: 0, maxAnimated: 1, yOffset: 4)

                            if let dict = vm.dictionary, !dict.groups.isEmpty {
                                Divider()
                                    .overlay(DesignTokens.Theme.Border.divider.color)

                                VStack(alignment: .leading, spacing: 6) {
                                    Text(locale.str(L10n.Translate.dictLabel))
                                        .font(DesignTokens.TypeScale.caption.swiftUIFont)
                                        .foregroundColor(DesignTokens.Theme.Text.secondary.color)

                                    ForEach(dict.groups) { group in
                                        HStack(alignment: .top, spacing: 8) {
                                            Text(group.pos)
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundColor(DesignTokens.Theme.Accent.fg.color)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(
                                                    DesignTokens.Theme.Accent.soft.color,
                                                    in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                )

                                            ScrollView(.horizontal, showsIndicators: false) {
                                                HStack(spacing: 5) {
                                                    ForEach(group.terms, id: \.self) { term in
                                                        Button {
                                                            vm.copyDictionaryTerm(term)
                                                        } label: {
                                                            Text(term)
                                                                .font(.system(size: 12.5))
                                                                .foregroundColor(DesignTokens.Theme.Text.primary.color)
                                                                .padding(.horizontal, 7)
                                                                .padding(.vertical, 2)
                                                                .background(
                                                                    DesignTokens.Theme.Control.track.color,
                                                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                                )
                                                        }
                                                        .buttonStyle(.plain)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if !vm.identifierVariants.isEmpty {
                        Divider()
                            .overlay(DesignTokens.Theme.Border.divider.color)
                            .padding(.top, 2)

                        HStack(spacing: DesignTokens.Space.s2) {
                            HStack(spacing: 4) {
                                Image(systemName: PinClipIcons.code)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(DesignTokens.Aurora.swiftUIGradient)
                                Text(locale.str(L10n.Translate.namingLabel))
                                    .font(DesignTokens.TypeScale.caption.swiftUIFont)
                                    .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                            }

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(vm.identifierVariants) { variant in
                                        Button {
                                            vm.copyIdentifier(variant)
                                        } label: {
                                            Text(variant.value)
                                                .font(DesignTokens.TypeScale.mono.swiftUIFont)
                                                .foregroundColor(DesignTokens.Theme.Text.primary.color)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 3.5)
                                                .background(
                                                    DesignTokens.Theme.Control.track.color,
                                                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control - 2, style: .continuous)
                                                )
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: DesignTokens.Radius.control - 2, style: .continuous)
                                                        .stroke(DesignTokens.Theme.Border.hairline.color, lineWidth: 0.75)
                                                )
                                        }
                                        .buttonStyle(.plain)
                                        .help(variant.style)
                                    }
                                }
                            }
                        }
                        .padding(.top, 2)
                    }
                }
            }
            .padding(DesignTokens.Space.s3)
            .background(
                DesignTokens.Theme.Card.rest.color,
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .stroke(DesignTokens.Theme.Border.hairline.color, lineWidth: 0.75)
            )
    }

    // MARK: - Image Mode

    @ViewBuilder
    private var imageModeView: some View {
        VStack(spacing: DesignTokens.Space.s2) {
            HStack(spacing: DesignTokens.Space.s2) {
                // ⭐2 Aurora segmented view mode switcher
                PinSegmentedControl(
                    options: imageViewModeOptions,
                    selection: $vm.imageViewMode,
                    compact: true
                )

                Spacer()

                if vm.imageResult != nil {
                    Button {
                        vm.pinTranslatedResult()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: PinClipIcons.pin)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(DesignTokens.Theme.Text.primary.color)
                            Text(locale.str(L10n.Translate.pinResult))
                                .font(DesignTokens.TypeScale.caption.swiftUIFont)
                                .foregroundColor(DesignTokens.Theme.Text.primary.color)
                        }
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background(
                            DesignTokens.Theme.Card.rest.color,
                            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                                .stroke(DesignTokens.Theme.Border.hairline.color, lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(locale.str(L10n.Translate.pinTooltip))

                    Button {
                        vm.copyAllImageText(translated: true)
                        imageCopyMorph.trigger()
                    } label: {
                        HStack(spacing: 5) {
                            PinCheckMorphVectorIcon(
                                spec: PinVectorIcons.copy,
                                isChecked: imageCopyMorph.isChecked,
                                size: 12.5,
                                normalColor: DesignTokens.Theme.Text.primary.color
                            )
                            Text(locale.str(L10n.Translate.copyAll))
                                .font(DesignTokens.TypeScale.caption.swiftUIFont)
                                .foregroundColor(
                                    imageCopyMorph.isChecked
                                        ? DesignTokens.Theme.Status.success.color
                                        : DesignTokens.Theme.Text.primary.color
                                )
                        }
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background(
                            DesignTokens.Theme.Card.rest.color,
                            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                                .stroke(DesignTokens.Theme.Border.hairline.color, lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            if vm.imageViewMode == 2, let res = vm.imageResult {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
                        ForEach(Array(res.blocks.enumerated()), id: \.element.id) { idx, blk in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(blk.original)
                                    .font(DesignTokens.TypeScale.caption.swiftUIFont)
                                    .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                                    .textSelection(.enabled)
                                Text(blk.translated)
                                    .font(.system(size: 14))
                                    .foregroundColor(DesignTokens.Theme.Text.primary.color)
                                    .textSelection(.enabled)
                            }
                            .padding(DesignTokens.Space.s3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                DesignTokens.Theme.Card.rest.color,
                                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                                    .stroke(DesignTokens.Theme.Border.hairline.color, lineWidth: 0.75)
                            )
                            .pinStaggerReveal(index: idx, maxAnimated: 20, yOffset: 4)
                        }
                    }
                }
            } else if let nsImg = vm.loadedImage {
                GeometryReader { geo in
                    let fitRect = ImageGeometry.aspectFitRect(imageSize: nsImg.size, in: geo.size)
                    ZStack(alignment: .topLeading) {
                        Image(nsImage: nsImg)
                            .resizable()
                            .scaledToFit()
                            .frame(width: fitRect.width, height: fitRect.height)
                            .position(x: fitRect.midX, y: fitRect.midY)

                        // ⭐3 Aurora Scan Beam during image OCR / translation
                        if vm.isLoading {
                            PinScanBeamView(isActive: vm.isLoading)
                                .frame(width: fitRect.width, height: fitRect.height)
                                .position(x: fitRect.midX, y: fitRect.midY)
                                .allowsHitTesting(false)
                        }

                        if vm.imageViewMode == 1 {
                            OcrTextOverlayView(
                                blocks: vm.ocrBlocksForLiveText,
                                imageRect: fitRect,
                                isChinese: locale.isChinese
                            )
                        } else if let res = vm.imageResult {
                            ForEach(Array(res.blocks.enumerated()), id: \.element.id) { idx, blk in
                                let boxW = max(24, blk.width * fitRect.width)
                                let boxH = max(14, blk.height * fitRect.height)
                                let cx = fitRect.minX + (blk.x + blk.width / 2) * fitRect.width
                                let cy = fitRect.minY + (blk.y + blk.height / 2) * fitRect.height
                                Text(blk.translated)
                                    .font(.system(size: max(9, min(boxH * 0.72, 22))))
                                    .lineLimit(nil)
                                    .minimumScaleFactor(0.55)
                                    .foregroundColor(Self.parseColor(blk.text_color, fallback: .white))
                                    .padding(.horizontal, 3)
                                    .padding(.vertical, 1)
                                    .frame(minWidth: boxW, minHeight: boxH, alignment: .leading)
                                    .background(
                                        Self.parseColor(blk.bg_color, fallback: Color.black.opacity(0.86)),
                                        in: RoundedRectangle(cornerRadius: 3)
                                    )
                                    .position(x: cx, y: cy)
                                    .pinStaggerReveal(index: idx, maxAnimated: 20, yOffset: 3)
                            }
                            .id(vm.resultRevision)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
            }
        }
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
}
