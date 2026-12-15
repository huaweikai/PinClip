import AppKit
import SwiftUI

final class TranslateViewModel: ObservableObject {
    @Published var sourceText: String = ""
    @Published var translatedText: String = ""
    @Published var targetLang: String = "auto"
    @Published var selectedProviderId: String?
    @Published var plugins: [TranslatorPluginView] = []
    @Published var isLoading: Bool = false
    @Published var statusLine: String = ""
    @Published var errorMessage: String?

    @Published var imagePath: String?
    @Published var imageResult: ImageTranslateFileResult?
    @Published var imageViewMode: Int = 0 // 0=overlay, 1=bilingual

    private let client: PinClipClient

    init(client: PinClipClient) {
        self.client = client
        refreshPlugins()
    }

    func refreshPlugins() {
        plugins = (try? client.listPlugins().filter { $0.enabled }) ?? []
        if selectedProviderId == nil {
            selectedProviderId = plugins.first(where: { $0.is_default })?.id ?? plugins.first?.id
        }
    }

    func translateCurrentText() {
        let text = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        imagePath = nil
        imageResult = nil
        isLoading = true
        errorMessage = nil
        let provider = selectedProviderId
        let target = targetLang
        let c = client

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let res = try c.translateText(text, providerId: provider, targetLang: target)
                DispatchQueue.main.async {
                    self.isLoading = false
                    self.translatedText = res.translated_text
                    self.statusLine = "\(res.provider_id) · \(res.detected_source_lang ?? "auto") → \(res.resolved_target_lang)"
                }
            } catch {
                DispatchQueue.main.async {
                    self.isLoading = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func translateImage(at path: String) {
        imagePath = path
        imageResult = nil
        isLoading = true
        errorMessage = nil
        let provider = selectedProviderId
        let target = targetLang
        let c = client

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let res = try c.translateImageFile(path, providerId: provider, targetLang: target)
                DispatchQueue.main.async {
                    self.isLoading = false
                    self.imageResult = res
                    self.statusLine = "\(res.provider_id) · \(res.blocks.count) blocks → \(res.resolved_target_lang)"
                }
            } catch {
                DispatchQueue.main.async {
                    self.isLoading = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }
}

struct TranslateView: View {
    @ObservedObject var vm: TranslateViewModel

    var body: some View {
        ZStack {
            VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
                .ignoresSafeArea()

            VStack(spacing: 10) {
                HStack {
                    Picker("引擎", selection: $vm.selectedProviderId) {
                        ForEach(vm.plugins) { plugin in
                            Text(plugin.name).tag(Optional(plugin.id))
                        }
                    }
                    .labelsHidden()
                    .frame(width: 160)

                    Picker("目标语言", selection: $vm.targetLang) {
                        Text("自动 (中⇄英)").tag("auto")
                        Text("简体中文").tag("zh-CN")
                        Text("English").tag("en")
                        Text("日本語").tag("ja")
                        Text("한국어").tag("ko")
                    }
                    .labelsHidden()
                    .frame(width: 130)

                    Spacer()
                    if vm.isLoading { ProgressView().controlSize(.small) }
                    Button("翻译") {
                        if let path = vm.imagePath {
                            vm.translateImage(at: path)
                        } else {
                            vm.translateCurrentText()
                        }
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                }

                if let path = vm.imagePath {
                    imageModeView(path: path)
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
                    Text("译文").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("复制") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(vm.translatedText, forType: .string)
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
    private func imageModeView(path: String) -> some View {
        VStack(spacing: 8) {
            Picker("视图", selection: $vm.imageViewMode) {
                Text("原位覆盖").tag(0)
                Text("双语对照").tag(1)
            }
            .pickerStyle(.segmented)

            if vm.imageViewMode == 1, let res = vm.imageResult {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(res.blocks) { blk in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(blk.original).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                Text(blk.translated).font(.system(size: 14)).textSelection(.enabled)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            } else if let nsImg = NSImage(contentsOfFile: path) {
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        Image(nsImage: nsImg)
                            .resizable()
                            .scaledToFit()
                            .frame(width: geo.size.width, height: geo.size.height)

                        if let res = vm.imageResult {
                            ForEach(res.blocks) { blk in
                                Text(blk.translated)
                                    .font(.system(size: max(10, blk.height * geo.size.height * 0.65)))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 3)
                                    .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 3))
                                    .position(
                                        x: (blk.x + blk.width / 2) * geo.size.width,
                                        y: (blk.y + blk.height / 2) * geo.size.height
                                    )
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }
}
