import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var vm: SettingsViewModel
    @ObservedObject var locale: ThemeLocaleService

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 224)

            Divider()

            detailArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 760, minHeight: 520)
        .ignoresSafeArea(.all, edges: .top)
    }

    // MARK: - Left Translucent macOS Sidebar

    private var sidebar: some View {
        ZStack {
            VisualEffectView(material: .sidebar, blendingMode: .behindWindow)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 0) {
                // Clearance for macOS traffic lights
                Spacer().frame(height: 36)

                // Brand Header
                HStack(spacing: 11) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color(red: 0.23, green: 0.51, blue: 0.96), Color(red: 0.11, green: 0.31, blue: 0.85)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 34, height: 34)
                            .shadow(color: Color.blue.opacity(0.25), radius: 4, y: 2)
                        Image(systemName: "paperclip")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text("PinClip")
                            .font(.system(size: 15, weight: .semibold))
                        Text(locale.t("macOS 原生版 · v0.2", "macOS Native · v0.2"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 20)

                // Navigation List
                VStack(spacing: 4) {
                    SidebarNavItem(
                        title: locale.t("常规与外观", "General"),
                        icon: "gearshape.fill",
                        tint: .blue,
                        isSelected: vm.selectedSection == .general
                    ) { vm.selectedSection = .general }

                    SidebarNavItem(
                        title: locale.t("剪贴板策略", "Clipboard"),
                        icon: "doc.on.clipboard.fill",
                        tint: .indigo,
                        isSelected: vm.selectedSection == .clipboard
                    ) { vm.selectedSection = .clipboard }

                    SidebarNavItem(
                        title: locale.t("全局快捷键", "Shortcuts"),
                        icon: "command",
                        tint: .purple,
                        isSelected: vm.selectedSection == .shortcuts
                    ) { vm.selectedSection = .shortcuts }

                    SidebarNavItem(
                        title: locale.t("翻译插件", "Plugins"),
                        icon: "puzzlepiece.extension.fill",
                        tint: .orange,
                        isSelected: vm.selectedSection == .plugins
                    ) { vm.selectedSection = .plugins }
                }
                .padding(.horizontal, 10)

                Spacer()

                // Sidebar Footer: Feedback + Data Folder
                VStack(alignment: .leading, spacing: 8) {
                    if let err = vm.errorBanner {
                        SidebarBanner(text: err, isError: true)
                    } else if let status = vm.statusBanner {
                        SidebarBanner(text: status, isError: false)
                    }

                    Button {
                        vm.openDataFolder()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                                .font(.system(size: 12))
                            Text(locale.t("打开数据目录", "Data Folder"))
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
            }
        }
    }

    // MARK: - Right Detail Area

    private var detailArea: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                switch vm.selectedSection {
                case .general:
                    generalSection
                case .clipboard:
                    clipboardSection
                case .shortcuts:
                    shortcutsSection
                case .plugins:
                    pluginsSection
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 30)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    // MARK: - Section 1: General

    private var generalSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionTitleHeader(
                title: locale.t("常规与外观", "General & Appearance"),
                subtitle: locale.t("快捷启动、系统外观与 macOS 隐私权限", "Quick launch, appearance, and macOS privacy permissions")
            )

            // Quick Launch Strip
            VStack(alignment: .leading, spacing: 8) {
                SectionSubLabel(locale.t("快速体验", "Quick Launch"))
                HStack(spacing: 10) {
                    QuickLaunchTile(
                        icon: "doc.on.clipboard",
                        title: locale.t("剪贴板", "Clipboard"),
                        shortcut: HotKeyManager.formatDisplay(vm.shortcuts.clipboard),
                        tint: .blue,
                        action: vm.actions.openClipboard
                    )
                    QuickLaunchTile(
                        icon: "character.book.closed",
                        title: locale.t("文本翻译", "Translate"),
                        shortcut: HotKeyManager.formatDisplay(vm.shortcuts.translate),
                        tint: .indigo,
                        action: vm.actions.openTranslate
                    )
                    QuickLaunchTile(
                        icon: "text.viewfinder",
                        title: locale.t("截图翻译", "OCR Trans"),
                        shortcut: HotKeyManager.formatDisplay(vm.shortcuts.screenshot_translate),
                        tint: .purple,
                        action: vm.actions.startScreenshotTranslate
                    )
                    QuickLaunchTile(
                        icon: "camera.viewfinder",
                        title: locale.t("截图贴图", "Screenshot"),
                        shortcut: HotKeyManager.formatDisplay(vm.shortcuts.screenshot),
                        tint: .orange,
                        action: vm.actions.startScreenshotPin
                    )
                }
            }

            // Preferences Card
            VStack(alignment: .leading, spacing: 8) {
                SectionSubLabel(locale.t("系统偏好", "Preferences"))
                SettingsCard {
                    SettingsRow(
                        title: locale.t("开机自动启动", "Launch at Login"),
                        subtitle: locale.t("登录 macOS 时静默常驻菜单栏（SMAppService）", "Start PinClip automatically in the menu bar")
                    ) {
                        Toggle("", isOn: $vm.launchAtLogin)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .onChange(of: vm.launchAtLogin) { val in
                                vm.updateLaunchAtLogin(val)
                            }
                    }

                    Divider().padding(.leading, 14)

                    SettingsRow(
                        title: locale.t("界面语言", "Interface Language"),
                        subtitle: locale.t("实时切换原生窗口与菜单栏显示语言", "Switch UI and menu bar language immediately")
                    ) {
                        Picker("", selection: $vm.language) {
                            Text(locale.t("跟随系统", "System")).tag("auto")
                            Text("简体中文").tag("zh-CN")
                            Text("English").tag("en")
                        }
                        .labelsHidden()
                        .frame(width: 136)
                        .onChange(of: vm.language) { val in
                            vm.updateLanguage(val)
                        }
                    }

                    Divider().padding(.leading, 14)

                    SettingsRow(
                        title: locale.t("外观主题", "Appearance"),
                        subtitle: locale.t("同步原生浅色 / 深色与毛玻璃材质", "Sync native macOS light / dark appearance")
                    ) {
                        Picker("", selection: $vm.theme) {
                            Text(locale.t("跟随系统", "Auto")).tag("auto")
                            Text(locale.t("浅色", "Light")).tag("light")
                            Text(locale.t("深色", "Dark")).tag("dark")
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 196)
                        .onChange(of: vm.theme) { val in
                            vm.updateTheme(val)
                        }
                    }
                }
            }

            // Permissions Card
            VStack(alignment: .leading, spacing: 8) {
                SectionSubLabel(locale.t("macOS 系统权限", "macOS Permissions"))
                SettingsCard {
                    SettingsRow(
                        title: locale.t("辅助功能", "Accessibility"),
                        subtitle: locale.t("用于划词取词（模拟 ⌘C）与剪贴板自动粘贴（模拟 ⌘V）", "Required for selection capture and auto-paste")
                    ) {
                        HStack(spacing: 8) {
                            PermissionBadge(granted: vm.permissions.accessibility, locale: locale)
                            Button(locale.t("前往设置", "Open")) {
                                vm.openAccessibilityPrivacySettings()
                            }
                            .controlSize(.small)
                        }
                    }

                    Divider().padding(.leading, 14)

                    SettingsRow(
                        title: locale.t("录屏与系统录音", "Screen Recording"),
                        subtitle: locale.t("用于区域截图、贴图与本地 Apple Vision OCR", "Required for screenshot capture and local OCR")
                    ) {
                        HStack(spacing: 8) {
                            PermissionBadge(granted: vm.permissions.screen_recording, locale: locale)
                            Button(locale.t("前往设置", "Open")) {
                                vm.openScreenRecordingPrivacySettings()
                            }
                            .controlSize(.small)
                        }
                    }

                    Divider().padding(.leading, 14)

                    HStack {
                        Text(locale.t("授权后如状态未刷新，点击右侧重新检测", "Recheck status after granting permissions in System Settings"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(locale.t("重新检查权限", "Recheck Permissions")) {
                            vm.checkPermissions(prompt: true)
                        }
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    // MARK: - Section 2: Clipboard

    private var clipboardSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionTitleHeader(
                title: locale.t("剪贴板隐私与保留策略", "Clipboard Privacy & Retention"),
                subtitle: locale.t("后台零分配监听，自动跳过敏感密码并按上限清理历史记录", "Low-overhead background watcher with password filtering and automatic pruning")
            )

            SettingsCard {
                SettingsRow(
                    title: locale.t("自动忽略密码管理器内容", "Ignore Password Managers"),
                    subtitle: locale.t("自动跳过 1Password、Bitwarden、iCloud 钥匙串等 Concealed / Transient 剪贴板标记", "Skip concealed clipboard items written by password managers")
                ) {
                    Toggle("", isOn: $vm.ignoreConcealed)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                Divider().padding(.leading, 14)

                SettingsRow(
                    title: locale.t("最大未置顶条数（0 = 不限）", "Max Unpinned Items (0 = Unlimited)"),
                    subtitle: locale.t("超出上限自动清理最旧未置顶记录，置顶记录始终保留", "Oldest unpinned items are pruned automatically; pinned items stay")
                ) {
                    HStack(spacing: 8) {
                        Text("\(vm.maxItems)")
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .frame(minWidth: 42, alignment: .trailing)
                        Stepper("", value: $vm.maxItems, in: 0...5000, step: 50)
                            .labelsHidden()
                    }
                }

                Divider().padding(.leading, 14)

                SettingsRow(
                    title: locale.t("保留天数（0 = 永久）", "Retention Days (0 = Forever)"),
                    subtitle: locale.t("超过指定天数的未置顶文本与图片将自动清理", "Expire unpinned items older than N days")
                ) {
                    HStack(spacing: 8) {
                        Text(vm.retentionDays == 0 ? locale.t("永久", "∞") : "\(vm.retentionDays)d")
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .frame(minWidth: 42, alignment: .trailing)
                        Stepper("", value: $vm.retentionDays, in: 0...365, step: 5)
                            .labelsHidden()
                    }
                }
            }

            HStack(spacing: 10) {
                Button(locale.t("保存策略", "Save Policy")) {
                    vm.saveClipboardPolicy()
                }
                .buttonStyle(.borderedProminent)

                Button(locale.t("立即清空未置顶记录", "Clear Unpinned Now"), role: .destructive) {
                    vm.clearUnpinnedClipboard()
                }
                .buttonStyle(.bordered)
            }
        }
    }

    // MARK: - Section 3: Shortcuts

    private var shortcutsSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionTitleHeader(
                title: locale.t("全局快捷键", "Global Shortcuts"),
                subtitle: locale.t("点击任意键帽框直接按下组合键录制（按 Esc 取消），保存后立即全局生效", "Click any keycap to record a new shortcut (Esc to cancel), then save to apply")
            )

            SettingsCard {
                shortcutRecorderRow(
                    field: .clipboard,
                    title: locale.t("剪贴板历史", "Clipboard History"),
                    subtitle: locale.t("唤起或隐藏悬浮剪贴板面板", "Toggle floating clipboard history panel")
                )
                Divider().padding(.leading, 14)

                shortcutRecorderRow(
                    field: .translate,
                    title: locale.t("划词 / 文本翻译", "Selection Translate"),
                    subtitle: locale.t("无污染抓取选中文本并立即翻译", "Capture selected text cleanly and translate")
                )
                Divider().padding(.leading, 14)

                shortcutRecorderRow(
                    field: .screenshotTranslate,
                    title: locale.t("截图翻译", "Screenshot Translate"),
                    subtitle: locale.t("框选区域 → Apple Vision OCR → 原位覆盖译文", "Select region → Vision OCR → in-place overlay")
                )
                Divider().padding(.leading, 14)

                shortcutRecorderRow(
                    field: .screenshot,
                    title: locale.t("截图 & 贴图", "Screenshot & Pin"),
                    subtitle: locale.t("框选区域进行贴图或标注", "Select region to pin or annotate")
                )
            }

            HStack(spacing: 10) {
                Button(locale.t("保存快捷键", "Save Shortcuts")) {
                    vm.saveShortcuts()
                }
                .buttonStyle(.borderedProminent)

                Button(locale.t("恢复默认", "Reset Defaults")) {
                    vm.resetShortcuts()
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func shortcutRecorderRow(field: ShortcutField, title: String, subtitle: String) -> some View {
        let isRecording = vm.recordingField == field
        let raw = vm.shortcutValue(for: field)
        let display = HotKeyManager.formatDisplay(raw)

        return SettingsRow(title: title, subtitle: subtitle) {
            Button {
                vm.toggleRecording(for: field)
            } label: {
                HStack(spacing: 6) {
                    if isRecording {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 6, height: 6)
                        Text(locale.t("请按下组合键...", "Press shortcut..."))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.accentColor)
                    } else {
                        Text(display)
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    }
                }
                .frame(minWidth: 118)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    isRecording ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(isRecording ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: isRecording ? 1.5 : 1)
                )
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Section 4: Plugins

    private var pluginsSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .bottom) {
                SectionTitleHeader(
                    title: locale.t("翻译插件管理", "Translator Plugins"),
                    subtitle: locale.t("支持内置引擎与声明式 JSON HTTP / 大模型自定义插件", "Built-in engines and declarative JSON HTTP / LLM plugins")
                )
                Spacer()
                HStack(spacing: 8) {
                    Button {
                        vm.reloadPlugins()
                    } label: {
                        Label(locale.t("重载", "Reload"), systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)

                    Button {
                        vm.openPluginsFolder()
                    } label: {
                        Label(locale.t("目录", "Folder"), systemImage: "folder")
                    }
                    .controlSize(.small)
                }
            }

            VStack(spacing: 10) {
                ForEach(vm.plugins) { plugin in
                    pluginCard(plugin)
                }
            }

            // Custom Plugin Installer Card
            VStack(alignment: .leading, spacing: 8) {
                SectionSubLabel(locale.t("安装自定义 HTTP / LLM 翻译插件", "Install Custom HTTP / LLM Plugin"))
                SettingsCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Text(locale.t("预设模板：", "Templates:"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(PluginTemplates.presets) { preset in
                                Button(preset.name) {
                                    vm.applyPresetTemplate(preset)
                                }
                                .controlSize(.small)
                            }
                        }

                        TextEditor(text: $vm.customPluginJson)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(height: 150)
                            .padding(6)
                            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(Color.primary.opacity(0.10), lineWidth: 1)
                            )

                        HStack {
                            Spacer()
                            Button(locale.t("安装 / 更新插件", "Install / Update Plugin")) {
                                vm.installCustomPlugin()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .padding(14)
                }
            }
        }
    }

    private func pluginCard(_ plugin: TranslatorPluginView) -> some View {
        let isExpanded = vm.expandedPluginId == plugin.id
        let isTesting = vm.testingPluginId == plugin.id

        return SettingsCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(plugin.name)
                                .font(.system(size: 13.5, weight: .semibold))
                            if plugin.is_default {
                                BadgePill(text: locale.t("默认", "Default"), tint: .accentColor)
                            }
                            BadgePill(
                                text: plugin.builtin ? locale.t("内置", "Built-in") : locale.t("自定义", "Custom"),
                                tint: .secondary
                            )
                            if !plugin.configured {
                                BadgePill(text: locale.t("待配置", "Setup Required"), tint: .orange)
                            }
                        }
                        Text(plugin.description)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Spacer()

                    HStack(spacing: 6) {
                        Button { vm.movePlugin(plugin, direction: "up") } label: {
                            Image(systemName: "chevron.up")
                        }
                        .buttonStyle(.borderless)
                        .help(locale.t("提高优先级", "Move Up"))

                        Button { vm.movePlugin(plugin, direction: "down") } label: {
                            Image(systemName: "chevron.down")
                        }
                        .buttonStyle(.borderless)
                        .help(locale.t("降低优先级", "Move Down"))

                        if plugin.enabled && !plugin.is_default {
                            Button(locale.t("设为默认", "Default")) {
                                vm.setDefaultPlugin(plugin)
                            }
                            .controlSize(.small)
                        }

                        if !plugin.config_schema.isEmpty {
                            Button(isExpanded ? locale.t("收起", "Hide") : locale.t("配置", "Config")) {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    vm.expandedPluginId = isExpanded ? nil : plugin.id
                                }
                            }
                            .controlSize(.small)
                        }

                        Button {
                            vm.testPlugin(plugin)
                        } label: {
                            if isTesting {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text(locale.t("测试", "Test"))
                            }
                        }
                        .controlSize(.small)
                        .disabled(isTesting)

                        Toggle("", isOn: Binding(
                            get: { plugin.enabled },
                            set: { _ in vm.togglePlugin(plugin) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                if isExpanded && !plugin.config_schema.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(plugin.config_schema) { field in
                            pluginConfigFieldView(plugin: plugin, field: field)
                        }

                        HStack {
                            if !plugin.builtin {
                                Button(locale.t("删除插件", "Delete"), role: .destructive) {
                                    vm.deleteCustomPlugin(plugin)
                                }
                                .controlSize(.small)
                            }
                            Spacer()
                            Button(locale.t("保存配置", "Save Config")) {
                                vm.savePluginConfig(plugin)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        .padding(.top, 4)
                    }
                    .padding(14)
                    .background(Color.primary.opacity(0.025))
                } else if !plugin.builtin && plugin.config_schema.isEmpty {
                    Divider()
                    HStack {
                        Spacer()
                        Button(locale.t("删除插件", "Delete"), role: .destructive) {
                            vm.deleteCustomPlugin(plugin)
                        }
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
        }
    }

    private func pluginConfigFieldView(plugin: TranslatorPluginView, field: PluginFieldSpec) -> some View {
        let binding = Binding<String>(
            get: { vm.configValue(pluginId: plugin.id, key: field.key) },
            set: { vm.setConfigValue($0, pluginId: plugin.id, key: field.key) }
        )

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(field.label)
                    .font(.system(size: 12, weight: .medium))
                if field.required {
                    Text("*").foregroundStyle(.red).font(.caption)
                }
            }

            switch field.field_type {
            case "secret":
                SecureField(field.placeholder ?? "", text: binding)
                    .textFieldStyle(.roundedBorder)
            case "textarea":
                TextEditor(text: binding)
                    .font(.system(size: 12))
                    .frame(height: 62)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12), lineWidth: 1))
            case "select":
                Picker("", selection: binding) {
                    ForEach(field.options ?? [], id: \.value) { opt in
                        Text(opt.label).tag(opt.value)
                    }
                }
                .labelsHidden()
            case "boolean":
                Toggle("", isOn: Binding(
                    get: { binding.wrappedValue.lowercased() == "true" },
                    set: { binding.wrappedValue = $0 ? "true" : "false" }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            default:
                TextField(field.placeholder ?? "", text: binding)
                    .textFieldStyle(.roundedBorder)
            }

            if let desc = field.description, !desc.isEmpty {
                Text(desc)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Native macOS Reusable Chrome Primitives

private struct SidebarNavItem: View {
    let title: String
    let icon: String
    let tint: Color
    let isSelected: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(tint.gradient)
                        .frame(width: 24, height: 24)
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                }
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? .primary : .primary.opacity(0.85))
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isSelected
                            ? Color.accentColor.opacity(0.18)
                            : (hovered ? Color.primary.opacity(0.06) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct SidebarBanner: View {
    let text: String
    let isError: Bool

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(isError ? .red : .green)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                (isError ? Color.red : Color.green).opacity(0.12),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
    }
}

private struct SectionTitleHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 21, weight: .semibold))
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }
}

private struct SectionSubLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
    }
}

private struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            control
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}

private struct QuickLaunchTile: View {
    let icon: String
    let title: String
    let shortcut: String
    let tint: Color
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(shortcut)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(
                hovered ? Color.primary.opacity(0.06) : Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(hovered ? tint.opacity(0.35) : Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct PermissionBadge: View {
    let granted: Bool
    @ObservedObject var locale: ThemeLocaleService

    var body: some View {
        Text(granted ? locale.t("已授权", "Granted") : locale.t("未授权", "Required"))
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(granted ? .green : .orange)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                (granted ? Color.green : Color.orange).opacity(0.14),
                in: Capsule()
            )
    }
}

private struct BadgePill: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundColor(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
    }
}
