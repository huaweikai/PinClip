import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var client: PinClipClient

    @State private var language: String = "auto"
    @State private var theme: String = "auto"
    @State private var ignoreConcealed: Bool = true
    @State private var maxItems: Int = 500
    @State private var retentionDays: Int = 30
    @State private var plugins: [TranslatorPluginView] = []
    @State private var permissions = SystemPermissionsStatus(platform: "macos", accessibility: false, screen_recording: false)

    var body: some View {
        TabView {
            Form {
                Picker("界面语言", selection: $language) {
                    Text("跟随系统").tag("auto")
                    Text("简体中文").tag("zh-CN")
                    Text("English").tag("en")
                }
                .onChange(of: language) { _, val in
                    try? client.invokeVoid("set_language", payload: ["language": val])
                }

                Picker("外观主题", selection: $theme) {
                    Text("跟随系统").tag("auto")
                    Text("浅色").tag("light")
                    Text("深色").tag("dark")
                }
                .onChange(of: theme) { _, val in
                    try? client.invokeVoid("set_theme", payload: ["theme": val])
                }

                Section("系统权限") {
                    LabeledContent("辅助功能（划词取词 / 自动粘贴）") {
                        Text(permissions.accessibility ? "已授权" : "未授权")
                            .foregroundStyle(permissions.accessibility ? .green : .orange)
                    }
                    LabeledContent("录屏权限（截图 & OCR）") {
                        Text(permissions.screen_recording ? "已授权" : "未授权")
                            .foregroundStyle(permissions.screen_recording ? .green : .orange)
                    }
                    Button("重新检查并请求权限") {
                        permissions = (try? client.getPermissions(promptAccessibility: true, promptScreen: true)) ?? permissions
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("常规", systemImage: "gearshape") }

            Form {
                Toggle("自动忽略密码管理器内容", isOn: $ignoreConcealed)
                Stepper("最大未置顶条数: \(maxItems)", value: $maxItems, in: 0...5000, step: 50)
                Stepper("保留天数: \(retentionDays) 天", value: $retentionDays, in: 0...365, step: 5)
                HStack {
                    Button("保存策略") {
                        try? client.invokeVoid("save_clipboard_settings", payload: [
                            "ignore_concealed": ignoreConcealed,
                            "max_items": maxItems,
                            "retention_days": retentionDays
                        ])
                    }
                    Button("清空未置顶记录", role: .destructive) {
                        try? client.clearUnpinned()
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("剪贴板", systemImage: "doc.on.clipboard") }

            List {
                ForEach(plugins) { plugin in
                    HStack {
                        VStack(alignment: .leading) {
                            HStack {
                                Text(plugin.name).font(.headline)
                                if plugin.is_default {
                                    Text("默认").font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.2), in: Capsule())
                                }
                            }
                            Text(plugin.description).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(plugin.enabled ? "已启用" : "已停用") {
                            plugins = (try? client.invoke("translate_set_plugin_enabled", payload: [
                                "id": plugin.id,
                                "enabled": !plugin.enabled
                            ])) ?? plugins
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .tabItem { Label("翻译插件", systemImage: "puzzlepiece.extension") }
        }
        .frame(width: 600, height: 440)
        .onAppear { loadState() }
    }

    private func loadState() {
        if let s = try? client.getAppSettings() {
            language = s.language
            theme = s.theme
            ignoreConcealed = s.clipboard.ignore_concealed
            maxItems = Int(s.clipboard.max_items)
            retentionDays = Int(s.clipboard.retention_days)
        }
        plugins = (try? client.listPlugins()) ?? []
        permissions = (try? client.getPermissions()) ?? permissions
    }
}
