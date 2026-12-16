import SwiftUI

struct SettingsView: View {
    @ObservedObject var vm: SettingsViewModel
    @ObservedObject var locale: ThemeLocaleService

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                generalTab
                    .tabItem { Label(locale.t("常规", "General"), systemImage: "gearshape") }

                clipboardTab
                    .tabItem { Label(locale.t("剪贴板", "Clipboard"), systemImage: "doc.on.clipboard") }

                shortcutsTab
                    .tabItem { Label(locale.t("快捷键", "Shortcuts"), systemImage: "keyboard") }

                pluginsTab
                    .tabItem { Label(locale.t("翻译插件", "Plugins"), systemImage: "puzzlepiece.extension") }
            }

            if let err = vm.errorBanner {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            } else if let status = vm.statusBanner {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            }
        }
        .frame(width: 620, height: 460)
    }

    private var generalTab: some View {
        Form {
            Section(locale.t("偏好设置", "Preferences")) {
                Toggle(locale.t("登录时自动启动 PinClip", "Launch PinClip at Login"), isOn: $vm.launchAtLogin)
                    .onChange(of: vm.launchAtLogin) { val in
                        vm.updateLaunchAtLogin(val)
                    }

                Picker(locale.t("界面语言", "Language"), selection: $vm.language) {
                    Text(locale.t("跟随系统", "System")).tag("auto")
                    Text("简体中文").tag("zh-CN")
                    Text("English").tag("en")
                }
                .onChange(of: vm.language) { val in
                    vm.updateLanguage(val)
                }

                Picker(locale.t("外观主题", "Appearance"), selection: $vm.theme) {
                    Text(locale.t("跟随系统", "System")).tag("auto")
                    Text(locale.t("浅色", "Light")).tag("light")
                    Text(locale.t("深色", "Dark")).tag("dark")
                }
                .onChange(of: vm.theme) { val in
                    vm.updateTheme(val)
                }

                HStack {
                    Button(locale.t("打开数据目录", "Open Data Folder")) {
                        vm.openDataFolder()
                    }
                    Button(locale.t("打开插件目录", "Open Plugins Folder")) {
                        vm.openPluginsFolder()
                    }
                }
            }

            Section(locale.t("系统权限", "System Permissions")) {
                LabeledContent(locale.t("辅助功能（划词取词 / 自动粘贴）", "Accessibility (Selection & Auto-Paste)")) {
                    Text(vm.permissions.accessibility ? locale.t("已授权", "Granted") : locale.t("未授权", "Not Granted"))
                        .foregroundStyle(vm.permissions.accessibility ? .green : .orange)
                }
                LabeledContent(locale.t("录屏权限（截图 & OCR）", "Screen Recording (Screenshot & OCR)")) {
                    Text(vm.permissions.screen_recording ? locale.t("已授权", "Granted") : locale.t("未授权", "Not Granted"))
                        .foregroundStyle(vm.permissions.screen_recording ? .green : .orange)
                }
                Button(locale.t("重新检查并请求权限", "Recheck & Request Permissions")) {
                    vm.checkPermissions(prompt: true)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var clipboardTab: some View {
        Form {
            Toggle(locale.t("自动忽略密码管理器内容", "Ignore Password Managers"), isOn: $vm.ignoreConcealed)
            Stepper(
                locale.t("最大未置顶条数: \(vm.maxItems)", "Max Unpinned Items: \(vm.maxItems)"),
                value: $vm.maxItems,
                in: 0...5000,
                step: 50
            )
            Stepper(
                locale.t("保留天数: \(vm.retentionDays) 天", "Retention Days: \(vm.retentionDays)d"),
                value: $vm.retentionDays,
                in: 0...365,
                step: 5
            )
            HStack {
                Button(locale.t("保存策略", "Save Policy")) {
                    vm.saveClipboardPolicy()
                }
                Button(locale.t("清空未置顶记录", "Clear Unpinned"), role: .destructive) {
                    vm.clearUnpinnedClipboard()
                }
            }
        }
        .formStyle(.grouped)
    }

    private var shortcutsTab: some View {
        Form {
            Section(locale.t("全局快捷键（如 Alt+V、Cmd+Shift+A）", "Global Shortcuts (e.g. Alt+V, Cmd+Shift+A)")) {
                TextField(locale.t("剪贴板历史", "Clipboard History"), text: $vm.shortcuts.clipboard)
                TextField(locale.t("划词 / 文本翻译", "Selection Translate"), text: $vm.shortcuts.translate)
                TextField(locale.t("截图翻译", "Screenshot Translate"), text: $vm.shortcuts.screenshot_translate)
                TextField(locale.t("截图 & 贴图", "Screenshot & Pin"), text: $vm.shortcuts.screenshot)
            }
            HStack {
                Button(locale.t("保存快捷键", "Save Shortcuts")) {
                    vm.saveShortcuts()
                }
                Button(locale.t("恢复默认", "Reset Defaults")) {
                    vm.resetShortcuts()
                }
            }
        }
        .formStyle(.grouped)
    }

    private var pluginsTab: some View {
        List {
            ForEach(vm.plugins) { plugin in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(plugin.name).font(.headline)
                            if plugin.is_default {
                                Text(locale.t("默认", "Default"))
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.2), in: Capsule())
                            }
                        }
                        Text(plugin.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if plugin.enabled && !plugin.is_default {
                        Button(locale.t("设为默认", "Set Default")) {
                            vm.setDefaultPlugin(plugin)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                    Button(plugin.enabled ? locale.t("已启用", "Enabled") : locale.t("已停用", "Disabled")) {
                        vm.togglePlugin(plugin)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }
}
