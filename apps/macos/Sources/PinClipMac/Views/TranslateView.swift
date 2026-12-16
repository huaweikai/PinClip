import AppKit
import SwiftUI

struct TranslateView: View {
    @ObservedObject var vm: TranslateViewModel
    @ObservedObject var locale: ThemeLocaleService

    var body: some View {
        ZStack {
            VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
                .ignoresSafeArea()

            VStack(spacing: 10) {
                HStack {
                    Picker(locale.t("引擎", "Engine"), selection: $vm.selectedProviderId) {
                        ForEach(vm.plugins) { plugin in
                            Text(plugin.name).tag(Optional(plugin.id))
                        }
                    }
                    .labelsHidden()
                    .frame(width: 165)
                    .onChange(of: vm.selectedProviderId) { _ in
                        if vm.imageResult != nil || !vm.translatedText.isEmpty {
                            vm.runPrimaryAction()
                        }
                    }

                    Picker(locale.t("目标语言", "Target"), selection: $vm.targetLang) {
                        Text(locale.t("自动 (中⇄英)", "Auto (ZH⇄EN)")).tag("auto")
                        Text("简体中文").tag("zh-CN")
                        Text("English").tag("en")
                        Text("日本語").tag("ja")
                        Text("한국어").tag("ko")
                    }
                    .labelsHidden()
                    .frame(width: 135)
                    .onChange(of: vm.targetLang) { _ in
                        if vm.imageResult != nil || !vm.translatedText.isEmpty {
                            vm.runPrimaryAction()
                        }
                    }

                    Spacer()
                    if vm.isLoading { ProgressView().controlSize(.small) }
                    Button(locale.t("翻译", "Translate")) {
                        vm.runPrimaryAction()
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                }

                if vm.imagePath != nil {
                    imageModeView
                } else {
                    textModeView
                }

                HStack {
                    if let err = vm.errorMessage {
                        Text(err).font(.caption).foregroundStyle(.red)
                    } else {
                        Text(vm.statusLine).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            .padding(14)
        }
        .frame(minWidth: 520, minHeight: 460)
    }

    private var textModeView: some View {
        VStack(spacing: 10) {
            TextEditor(text: $vm.sourceText)
                .font(.system(size: 14))
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                .frame(minHeight: 120)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(locale.t("译文", "Translation")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(locale.t("复制", "Copy")) {
                        vm.copyTranslatedText()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                ScrollView {
                    Text(vm.translatedText)
                        .font(.system(size: 14.5))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    @ViewBuilder
    private var imageModeView: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Picker(locale.t("视图", "View"), selection: $vm.imageViewMode) {
                    Text(locale.t("原位覆盖", "Overlay")).tag(0)
                    Text(locale.t("原图选字", "Live-Text")).tag(1)
                    Text(locale.t("双语对照", "Bilingual")).tag(2)
                }
                .pickerStyle(.segmented)

                if vm.imageResult != nil {
                    Button(locale.t("复制译文", "Copy Trans")) {
                        vm.copyAllImageText(translated: true)
                    }
                    .controlSize(.small)
                }
            }

            if vm.imageViewMode == 2, let res = vm.imageResult {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(res.blocks) { blk in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(blk.original)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                Text(blk.translated)
                                    .font(.system(size: 14))
                                    .textSelection(.enabled)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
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

                        if vm.imageViewMode == 1 {
                            OcrTextOverlayView(
                                blocks: vm.ocrBlocksForLiveText,
                                imageRect: fitRect,
                                showSelectionHighlight: true
                            )
                        } else if let res = vm.imageResult {
                            ForEach(res.blocks) { blk in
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
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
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
